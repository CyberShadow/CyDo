import { assert, describe, it, expect, beforeAll, vi } from "vitest";
import { parseShellSemantic, shellStartDirectory } from "./shellSemantic";
import * as shellParser from "./shellParser";
import {
  loadParsedShellDocument,
  type ParsedShellDocument,
} from "./shellParser";
import { configureTreeSitterAssets } from "./treeSitterRuntime";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import { shellOutputView } from "./shellOutput";
import type {
  NumberingLayer,
  OutputSegment,
  ReadRange,
  RowsSegment,
} from "./shellOutput";
import { analyzeShellDocument } from "./shellSourceTree";
import { toolProgram, analyzeEmbedded } from "./embeddedFlow";
import {
  buildFlowSourceTree,
  isFileWriteFlow,
  resolveFlowLanguage,
  toolOutput,
} from "./contentFlow";
import type { ShellSemantic } from "./shellSemantic";

const unsupportedScript = (
  reason = "only cat, nl, sed, head, tail, git, diff, and interpreters are recognized",
) => ({ ok: false, code: "unsupported_command", reason });
const unsupportedHeredoc = unsupportedScript("unsupported heredoc command");

it.each([
  ["sqlite3 db <<'EOF'\nSELECT 1;\nEOF", unsupportedHeredoc],
  ["psql <<EOF\nSELECT 1;\nEOF", unsupportedHeredoc],
  ["jq '.x' f", unsupportedScript()],
])("keeps the classifier result for %s", async (command, expected) => {
  await expect(parseShellSemantic(command)).resolves.toEqual(expected);
});

it("keeps the cat write before a SQLite command", async () => {
  const result = await parseShellSemantic(
    "cat >f <<EOF\nbody\nEOF\nsqlite3 f.db 'x'",
  );
  expect(result).toMatchObject({ ok: true, value: { kind: "write" } });
});

const all = { type: "all" } as const;
const nl = {
  kind: "nl",
  width: 6,
  separator: "\t",
  startsAtOne: true,
  lastRowMayBeUnterminated: false,
} as const;
const numberedCat = { ...nl, lastRowMayBeUnterminated: true } as const;
const grep = { kind: "grep", context: false } as const;

function fileRows(
  filePath: string,
  range: ReadRange = all,
  numbering: NumberingLayer | null = null,
): RowsSegment {
  return {
    kind: "rows",
    source: { kind: "file", origin: { kind: "worktree", filePath }, range },
    numbering,
  };
}

function gitRows(
  filePath: string,
  range: ReadRange = all,
  numbering: NumberingLayer | null = null,
): RowsSegment {
  return {
    ...fileRows(filePath, range, numbering),
    source: { kind: "file", origin: { kind: "git-object", filePath }, range },
  };
}

function unpositionedRows(
  language: string,
  numbering: NumberingLayer | null = null,
): RowsSegment {
  return {
    kind: "rows",
    source: { kind: "unpositioned", language },
    numbering,
  };
}

const literal = (text: string): OutputSegment => ({ kind: "literal", text });
const summaryLine = (): OutputSegment => ({ kind: "summary-line" });
const diff = (): OutputSegment => ({ kind: "diff" });

const segmentsOf = (value: ShellSemantic) =>
  "output" in value ? value.output : undefined;

function plan(value: ShellSemantic) {
  const segments = segmentsOf(value);
  if (!segments) return;
  const view = shellOutputView(segments);
  if (view.ok && view.value.kind === "plan") return view.value.plan;
}

function withoutCommand({ command: _command, ...semantic }: ShellSemantic) {
  return semantic;
}

const processLike = (
  globalThis as typeof globalThis & {
    process: {
      getBuiltinModule(name: string): unknown;
      env: { PATH?: string };
    };
  }
).process;

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

async function buildLoadedShellSourceTree(source: string) {
  const flow = await analyzeEmbedded(toolProgram("bash"), source);
  assert(flow, source);
  return buildFlowSourceTree(flow);
}

it("returns an unsupported command result for a 4,000-command && chain", async () => {
  const source = Array(4_000).fill("true").join(" && ");
  await expect(parseShellSemantic(source)).resolves.toMatchObject({
    ok: false,
    code: "unsupported_command",
  });
});

it("returns an unsupported command result for a long && chain with redirects", async () => {
  const source = Array(4_000).fill("true >out").join(" && ");
  await expect(parseShellSemantic(source)).resolves.toMatchObject({
    ok: false,
    code: "unsupported_command",
  });
});

it("classifies a 4,000-stage read pipeline", async () => {
  const source = ["cat file", ...Array<string>(3_999).fill("head -n 1")].join(
    " | ",
  );
  await expect(parseShellSemantic(source)).resolves.toMatchObject({
    ok: true,
    value: {
      kind: "output",
      output: [fileRows("file", { type: "head", count: 1 })],
    },
  });
});

it("classifies a diff source in a 4,000-stage formatting pipeline", async () => {
  const source = ["git diff", ...Array<string>(3_999).fill("head -n 1")].join(
    " | ",
  );
  await expect(parseShellSemantic(source)).resolves.toMatchObject({
    ok: true,
    value: { kind: "output", command: source, output: [diff()] },
  });
});

it("returns an unsupported command result for a 4,000-command Python wrapper chain", async () => {
  const source = Array(4_000).fill("python -c 'pass'").join(" && ");
  await expect(parseShellSemantic(source)).resolves.toMatchObject({
    ok: false,
    code: "unsupported_command",
  });
});

it("rejects an unsupported Python command after 3,999 literal cd commands", async () => {
  const source = [
    ...Array<string>(3_999).fill("cd /tmp"),
    "python -c 'pass'",
  ].join(" && ");
  await expect(parseShellSemantic(source)).resolves.toEqual(
    unsupportedScript(),
  );
});

// ---------------------------------------------------------------------------
// Accepted read forms
// ---------------------------------------------------------------------------

describe("cat reads", () => {
  it.each(["café.md", "漢字.md", "🧪.md"])(
    "classifies a read from the bare Unicode path %s",
    async (path) => {
      await expect(parseShellSemantic(`cat ${path}`)).resolves.toMatchObject({
        ok: true,
        value: { kind: "output", output: [fileRows(path)] },
      });
    },
  );

  it("cat README.md → read with filePath", async () => {
    const r = await parseShellSemantic("cat README.md");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([
      fileRows("README.md", { type: "all" }),
    ]);
  });

  it("cat -- README.md → read", async () => {
    const r = await parseShellSemantic("cat -- README.md");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([fileRows("README.md")]);
  });

  it("keeps a terminal semicolon structurally visible and conservative", async () => {
    await expect(parseShellSemantic("cat README.md;")).resolves.toEqual({
      ok: false,
      code: "unsupported_command",
      reason: "malformed program boundaries",
    });
  });
});

describe("nl reads", () => {
  it("nl -ba -w 4 -s ': ' source/app.d → rows with custom nl formatting", async () => {
    const r = await parseShellSemantic("nl -ba -w 4 -s ': ' source/app.d");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([
      fileRows("source/app.d", all, { ...nl, width: 4, separator: ": " }),
    ]);
  });
});

describe("numbered cat reads", () => {
  it.each(["cat -n f.d", "cat f.d | cat -n", "cat --number f.d", "cat f.d -n"])(
    "%s produces numbered rows that may end without a newline",
    async (command) => {
      const result = await parseShellSemantic(command);
      const reference = await parseShellSemantic("nl -ba f.d");
      assert(result.ok);
      assert(reference.ok);
      expect(result.value.command).toBe(command);
      expect(segmentsOf(reference.value)).toEqual([fileRows("f.d", all, nl)]);
      expect(segmentsOf(result.value)).toEqual([
        fileRows("f.d", all, numberedCat),
      ]);
    },
  );

  it.each(["-b", "-nA"])("rejects the cat option %s", async (option) => {
    await expect(parseShellSemantic(`cat ${option} f.d`)).resolves.toEqual({
      ok: false,
      code: "unsupported_option",
      reason: `unsupported cat option ${option}`,
    });
  });
});

describe("strict shell argv", () => {
  it.each([
    ["cat f | sed -z -n 1,1p | head -2", "-z"],
    ["sed junk -n 1,2p f", "junk"],
    ["sed -n 1,2p f -z", "-z"],
    ["sed -n 1,2p f extra", "extra"],
    ["sed -n 1,9007199254740993p f", "9007199254740993"],
    [
      "head -n 9007199254740993 f | head -n 9007199254740994",
      "9007199254740993",
    ],
    ["head -n9007199254740993 f", "-n9007199254740993"],
    ["head -9007199254740993 f", "-9007199254740993"],
    ["head -n 0x10 f", "0x10"],
    ["head -n 2e0 f", "2e0"],
    ["head f -2", "-2"],
    ["tail -n +9007199254740993 f", "+9007199254740993"],
    ["tail -n9007199254740993 f", "-n9007199254740993"],
    ["tail -9007199254740993 f", "-9007199254740993"],
    ["tail -2 -n 1 f", "-n"],
    ["tail -n +2 -n 1 f", "-n"],
    ["head -n 2 -n1 f", "-n1"],
    ["tail f -2", "-2"],
    ["nl -w 2147483648 f", "2147483648"],
    ["nl -w 9007199254740991 f", "9007199254740991"],
    ["nl -w 9007199254740993 f", "9007199254740993"],
    ["nl -w 2e0 f", "2e0"],
    ["nl f -z", "-z"],
    ["cat -- -", "-"],
    ['cat ""', '""'],
    ["cat f && cd -Z /tmp", "-Z"],
    ["cd -Z y && cat f", "-Z"],
    ["cd a b && cat f", "b"],
    ["cd a >out && cat f", ">"],
    ["grep -n p f -z", "-z"],
    ["rg -n p f --json", "--json"],
    ["rg -n p f extra", "extra"],
    ["cat f | grep -n p extra", "extra"],
  ])("rejects %s and names %s", async (command, token) => {
    const result = await parseShellSemantic(command);
    expect(result.ok, command).toBe(false);
    if (!result.ok) expect(result.reason).toContain(token);
  });

  it.each([
    ["cat -- -n", "-n"],
    ["head -n 2 -- -n", "-n"],
    ["tail -n +2 -- -n", "-n"],
    ["sed -n -- 1,2p -n", "-n"],
    ["sed -n 1,2p -- -n", "-n"],
    ["nl -ba -- -n", "-n"],
  ])("uses the literal file operand in %s", async (command, filePath) => {
    await expect(parseShellSemantic(command)).resolves.toMatchObject({
      ok: true,
      value: {
        kind: "output",
        output: [
          { kind: "rows", source: { origin: { kind: "worktree", filePath } } },
        ],
      },
    });
  });

  it("accepts GNU nl's maximum field width", async () => {
    await expect(
      parseShellSemantic("nl -w 2147483647 f"),
    ).resolves.toMatchObject({
      ok: true,
      value: {
        kind: "output",
        output: [fileRows("f", all, { ...nl, width: 2147483647 })],
      },
    });
  });

  it("rejects unsafe sed addresses on the ls readback path", async () => {
    await expect(
      parseShellSemantic("ls -l f && sed -n 1,9007199254740993p f"),
    ).resolves.toEqual({
      ok: false,
      code: "invalid_range",
      reason:
        "sed line numbers must be positive safe decimal integers: 1,9007199254740993p",
    });
  });
});

describe("sed reads", () => {
  it("sed -n '10,20p' web/src/main.tsx → read with lines range", async () => {
    const r = await parseShellSemantic("sed -n '10,20p' web/src/main.tsx");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([
      fileRows("web/src/main.tsx", { type: "lines", start: 10, end: 20 }),
    ]);
  });
});

describe("head reads", () => {
  it("head -n 25 README.md → read with head range", async () => {
    const r = await parseShellSemantic("head -n 25 README.md");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([
      fileRows("README.md", { type: "head", count: 25 }),
    ]);
  });

  it("head README.md → read with the first 10 lines", async () => {
    const r = await parseShellSemantic("head README.md");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([
      fileRows("README.md", { type: "head", count: 10 }),
    ]);
  });

  it("head -n50 Cargo.toml → read with no space (Codex parity)", async () => {
    const r = await parseShellSemantic("head -n50 Cargo.toml");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([
      fileRows("Cargo.toml", { type: "head", count: 50 }),
    ]);
  });

  it("head -20 README.md → read with compact count", async () => {
    const r = await parseShellSemantic("head -20 README.md");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([
      fileRows("README.md", { type: "head", count: 20 }),
    ]);
  });
});

describe("tail reads", () => {
  it("tail -n +40 README.md → read with tail range", async () => {
    const r = await parseShellSemantic("tail -n +40 README.md");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([
      fileRows("README.md", { type: "tail", startLine: 40 }),
    ]);
  });

  it("tail -n+10 README.md → read with no space (Codex parity)", async () => {
    const r = await parseShellSemantic("tail -n+10 README.md");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([
      fileRows("README.md", { type: "tail", startLine: 10 }),
    ]);
  });

  it("tail -n 30 README.md → read with tail-count range (v2 parity)", async () => {
    const r = await parseShellSemantic("tail -n 30 README.md");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([
      fileRows("README.md", { type: "tail-count", count: 30 }),
    ]);
  });

  it("tail README.md → read with the last 10 lines", async () => {
    const r = await parseShellSemantic("tail README.md");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([
      fileRows("README.md", { type: "tail-count", count: 10 }),
    ]);
  });

  it("tail -20 README.md → read with compact count", async () => {
    const r = await parseShellSemantic("tail -20 README.md");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([
      fileRows("README.md", { type: "tail-count", count: 20 }),
    ]);
  });
});

// ---------------------------------------------------------------------------
// Pipeline reads
// ---------------------------------------------------------------------------

describe("pipe reads (should succeed as Read)", () => {
  it("cat file.txt | head -5 → read with filePath file.txt", async () => {
    const r = await parseShellSemantic("cat file.txt | head -5");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([
      fileRows("file.txt", { type: "head", count: 5 }),
    ]);
  });

  it("cat tui/Cargo.toml | sed -n '1,200p' → read with filePath tui/Cargo.toml", async () => {
    const r = await parseShellSemantic("cat tui/Cargo.toml | sed -n '1,200p'");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([
      fileRows("tui/Cargo.toml", { type: "lines", start: 1, end: 200 }),
    ]);
  });

  it.each([
    ["nl -w 3 -s ': ' f.d | sed -n 2,4p", 3, ": ", "d"],
    ["git show HEAD:x.svg | nl -ba | sed -n 1,20p", 6, "\t", "xml"],
  ])(
    "preserves the gutter format for %s",
    async (command, width, separator, language) => {
      const result = await parseShellSemantic(command);
      expect(result.ok).toBe(true);
      if (!result.ok) return;
      expect(plan(result.value)?.blocks[0]?.format).toEqual({
        kind: "nl-line-number-prefixed",
        width,
        separator,
        format: { kind: "content", language },
      });
    },
  );

  it.each([
    ["nl -s '' f.d", "nl -s separator must not be empty"],
    ["nl -s 5 f.d", "nl -s separator must not start with a digit"],
    [
      "nl -ba -s 1x f.d | sed -n 1,2p",
      "nl -s separator must not start with a digit",
    ],
  ])(
    "rejects a separator that cannot delimit the gutter in %s",
    async (command, reason) => {
      await expect(parseShellSemantic(command)).resolves.toEqual({
        ok: false,
        code: "unsupported_option",
        reason,
      });
    },
  );

  it.each([
    ["LF", "\n"],
    ["CR", "\r"],
  ])("rejects an nl separator containing %s", async (_label, separator) => {
    await expect(
      parseShellSemantic(`nl -ba -s '${separator}' f.d | sed -n 1,2p`),
    ).resolves.toEqual({
      ok: false,
      code: "unsupported_option",
      reason: "nl -s separator must not contain a line terminator",
    });
  });

  it("nl -ba src/main.rs | sed -n '1200,1720p' → read with line numbers and selected range", async () => {
    const r = await parseShellSemantic(
      "nl -ba src/main.rs | sed -n '1200,1720p'",
    );
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([
      fileRows(
        "src/main.rs",
        { type: "lines", start: 1200, end: 1720 },
        { ...nl, startsAtOne: false },
      ),
    ]);
    expect(plan(r.value)?.blocks[0]?.format).toEqual({
      kind: "nl-line-number-prefixed",
      width: 6,
      separator: "\t",
      format: { kind: "content", language: "rust" },
    });
  });

  it.each([
    [
      "sed -n '260,640p' src/main.rs | nl -ba",
      "src/main.rs",
      { type: "lines", start: 260, end: 640 },
      "rust",
    ],
    [
      "sed -n 10,20p f.d | nl",
      "f.d",
      { type: "lines", start: 10, end: 20 },
      "d",
    ],
    ["tail -n +3 f.d | nl -ba", "f.d", { type: "tail", startLine: 3 }, "d"],
  ] as const)(
    "%s preserves the file range and plans an nl gutter",
    async (command, filePath, range, language) => {
      const r = await parseShellSemantic(command);
      expect(r.ok).toBe(true);
      assert(r.ok);
      expect(segmentsOf(r.value)).toEqual([fileRows(filePath, range, nl)]);
      expect(plan(r.value)?.blocks[0]?.format).toEqual({
        kind: "nl-line-number-prefixed",
        width: 6,
        separator: "\t",
        format: { kind: "content", language },
      });
    },
  );

  it("cat file.txt | wc -l → reject (opaque transform over file-read)", async () => {
    const r = await parseShellSemantic("cat file.txt | wc -l");
    expect(r).toMatchObject({ ok: false, reason: "wc output is not planned" });
  });

  it("cat file.txt | sort | head -5 → reject at the opaque stage", async () => {
    const r = await parseShellSemantic("cat file.txt | sort | head -5");
    expect(r).toMatchObject({
      ok: false,
      reason: "sort output is not planned",
    });
  });
});

describe("pipe reads (should reject)", () => {
  it("cat file.txt | rm -rf / → reject (rm is not formatting)", async () => {
    const r = await parseShellSemantic("cat file.txt | rm -rf /");
    expect(r.ok).toBe(false);
  });

  it("echo hello | cat → reject (no primary file operand)", async () => {
    const r = await parseShellSemantic("echo hello | cat");
    expect(r.ok).toBe(false);
  });
});

describe("stream composition", () => {
  it.each([
    "cat f.md | tee copy.md",
    "cat f.md | tee -a copy.md",
    "cat f.md | tee -- copy.md",
    "cat f.md | tee ../out.log",
    "cat f.md | cat -",
    "cat f.md | cat - -",
  ])("%s preserves the source file rows", async (command) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: true,
      value: { kind: "output", command, output: [fileRows("f.md")] },
    });
  });

  it.each([
    ["cd /dev && cat /tmp/f.md | tee null | cat", "/tmp/f.md"],
    ["cd sub && cat f.md | tee out.log | cat", "sub/f.md"],
  ])("%s preserves the source file rows", async (command, path) => {
    await expect(parseShellSemantic(command)).resolves.toMatchObject({
      ok: true,
      value: { kind: "output", output: [fileRows(path)] },
    });
  });

  it.each(["/dev/stdout/", "copy.md/", ".", ".."])(
    "rejects the tee directory operand %s",
    async (target) => {
      await expect(
        parseShellSemantic(`cat f.md | tee ${target} | cat`),
      ).resolves.toEqual(
        unsupportedScript("unsupported tee directory operand"),
      );
    },
  );

  it.each([
    [
      "cat f.md | tee /tmp/../dev/stdout | cat",
      "tee device operand aliases output",
    ],
    [
      "cd /dev && cat /tmp/f.md | tee stdout | cat",
      "tee device operand aliases output",
    ],
    [
      "cd /dev && cat /tmp/f.md | tee ./stdout | cat",
      "tee device operand aliases output",
    ],
    [
      "cd /dev && cat /tmp/f.md | tee ../dev/stdout | cat",
      "tee device operand aliases output",
    ],
    [
      "cd / && cat /tmp/f.md | tee dev/stdout | cat",
      "tee device operand aliases output",
    ],
    [
      "cd /proc/self && cat /tmp/f.md | tee fd/1 | cat",
      "unsupported tee device operand",
    ],
    [
      "cd ../.. && cat /tmp/f.md | tee dev/stdout | cat",
      "unsupported tee device operand",
    ],
    ["cat f.md | tee dev/stdout | cat", "unsupported tee device operand"],
    [
      "cat f.md | tee ../../../../../../dev/stdout | cat",
      "unsupported tee device operand",
    ],
    ["cat f.md | tee dev/null | cat", "unsupported tee device operand"],
  ])("rejects %s", async (command, reason) => {
    await expect(parseShellSemantic(command)).resolves.toMatchObject({
      ok: false,
      reason,
    });
  });

  it.each([
    "cat f.md | tee -x copy.md",
    "git diff | tee -x d.patch",
    "cat -",
    "cat - f.md",
  ])("rejects %s", async (command) => {
    await expect(parseShellSemantic(command)).resolves.toMatchObject({
      ok: false,
    });
  });

  it.each([
    ["tail -n +1 f.d | sed -n 1,5p", { type: "lines", start: 1, end: 5 }],
    ["sed -n 2,6p f.d | tail -n +1", { type: "lines", start: 2, end: 6 }],
  ] as const)("preserves the sed range for %s", async (command, range) => {
    const result = await parseShellSemantic(command);
    expect(result).toMatchObject({
      ok: true,
      value: { kind: "output", output: [fileRows("f.d", range)] },
    });
    assert(result.ok);
    expect(plan(result.value)?.blocks[0]).toMatchObject({
      id: "0",
      document: { filePath: "f.d", preview: true },
    });
  });

  it("sed followed by head selects the first three file lines", async () => {
    await expect(
      parseShellSemantic("cat file.txt | sed -n '1,20p' | head -3"),
    ).resolves.toMatchObject({
      ok: true,
      value: {
        kind: "output",
        output: [fileRows("file.txt", { type: "head", count: 3 })],
      },
    });
  });

  it("rg followed by head preserves the search semantic", async () => {
    const direct = await parseShellSemantic("rg -n needle README.md");
    const sliced = await parseShellSemantic(
      "rg -n needle README.md | head -n 5",
    );
    expect(direct.ok).toBe(true);
    expect(sliced.ok).toBe(true);
    assert(direct.ok && sliced.ok);
    expect(segmentsOf(direct.value)).toBeDefined();
    expect(segmentsOf(sliced.value)).toEqual(segmentsOf(direct.value));
  });

  it("searches a sliced file with rg", async () => {
    await expect(
      parseShellSemantic("sed -n '10,20p' file.txt | rg -n needle"),
    ).resolves.toMatchObject({
      ok: true,
      value: {
        kind: "output",
        output: [
          fileRows("file.txt", { type: "lines", start: 10, end: 20 }, grep),
        ],
      },
    });
  });

  it.each([
    ["cat f.d | cat", { type: "all" }],
    ["cat f.d | head", { type: "head", count: 10 }],
    ["cat f.d | head | sed -n 5,20p", { type: "lines", start: 5, end: 10 }],
    ["head -n 5 f.d | tail", { type: "head", count: 5 }],
    ["sed -n 2,6p f.d | head", { type: "lines", start: 2, end: 6 }],
    ["sed -n 10,20p f.d | head -5", { type: "lines", start: 10, end: 14 }],
    ["head -n 20 f.d | sed -n 5,8p", { type: "lines", start: 5, end: 8 }],
    ["tail -n +10 f.d | head -n 3", { type: "lines", start: 10, end: 12 }],
    ["tail -n +10 f.d | tail -n +3", { type: "tail", startLine: 12 }],
    ["head -n 5 f.d | head -n 9", { type: "head", count: 5 }],
    ["sed -n 2,6p f.d | head -n 9", { type: "lines", start: 2, end: 6 }],
    ["tail -n 3 f.d | head -n 5", { type: "tail-count", count: 3 }],
    ["tail -n 9 f.d | tail -n 3", { type: "tail-count", count: 3 }],
  ] as const)("%s composes the read range", async (command, range) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: true,
      value: {
        kind: "output",
        command,
        output: [fileRows("f.d", range)],
      },
    });
  });

  it.each([
    ["nl f.d | head -5", { type: "head", count: 5 }],
    ["head -5 f.d | nl", { type: "head", count: 5 }],
    ["nl f.d | cat", { type: "all" }],
  ] as const)("%s preserves nl numbering", async (command, range) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: true,
      value: {
        kind: "output",
        command,
        output: [fileRows("f.d", range, nl)],
      },
    });
  });

  it.each([
    [
      "tail -n +9007199254740991 f.d | tail -n +3",
      "line range exceeds integer precision",
    ],
    ["head -n 5 f.d | sed -n 7,9p", "slice selects no lines of its input"],
    ["tail f.d | head -2 | wc -l", "wc output is not planned"],
    ["nl f.d | nl", "nested nl numbering is not supported"],
    ["nl f.d | grep -n x", "search over nl-numbered output is not supported"],
    ["nl f.d | wc -l", "wc output is not planned"],
    ["grep -n p f.d | nl", "nl numbering of search output is not supported"],
    ["grep -n p f.d | grep -n q", "search over search output is not supported"],
    ["grep -n p f.d | wc -l", "wc output is not planned"],
    ["git diff | grep -n x", "search over diff output is not supported"],
    ["cat f.d | head -n 2 g.d", "pipeline has multiple read stages"],
  ])("%s rejects with the failing stage's reason", async (command, reason) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "unsafe_shell_syntax",
      reason,
    });
  });

  it.each([
    "head -5 | tail -2",
    "sed -n 1,150p",
    "head -15",
    "tail -n 5",
    "tail -n +3",
    "head",
    "cat",
  ])("grep -n p f.d | %s preserves the search semantic", async (filters) => {
    const direct = await parseShellSemantic("grep -n p f.d");
    const filtered = await parseShellSemantic(`grep -n p f.d | ${filters}`);
    expect(direct.ok).toBe(true);
    expect(filtered.ok).toBe(true);
    assert(direct.ok && filtered.ok);
    expect(segmentsOf(direct.value)).toBeDefined();
    expect(segmentsOf(filtered.value)).toEqual(segmentsOf(direct.value));
  });

  it.each([
    [
      "sed -n 10,20p f.d | grep -n x",
      fileRows("f.d", { type: "lines", start: 10, end: 20 }, grep),
    ],
    [
      "tail -n 30 f.d | grep -n x",
      fileRows("f.d", { type: "tail-count", count: 30 }, grep),
    ],
    ["git show HEAD:f.d | grep -n x | head -3", gitRows("f.d", all, grep)],
  ] as const)(
    "%s preserves the search source and D output plan",
    async (command, rows) => {
      const composed = await parseShellSemantic(command);
      expect(composed).toMatchObject({
        ok: true,
        value: { kind: "output", output: [rows] },
      });
      assert(composed.ok);
      expect(plan(composed.value)?.blocks[0]?.format).toEqual({
        kind: "individual-lines",
        format: {
          kind: "line-number-prefixed",
          format: { kind: "content", language: "d" },
        },
      });
    },
  );

  it.each([
    "git diff | nl | sed -n 1,5p",
    "git diff | sed -n 1,5p | nl",
    "git diff | tee d.patch",
    "git diff | cat",
  ])("%s preserves the diff semantic", async (command) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: true,
      value: { kind: "output", command, output: [diff()] },
    });
  });

  it("composes a read range over a git object without a worktree output plan", async () => {
    const command = "git show HEAD:f.d | sed -n 2,4p | head -2";
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: true,
      value: {
        kind: "output",
        command,
        output: [gitRows("f.d", { type: "lines", start: 2, end: 3 })],
      },
    });
  });

  it("reports an opaque stage at the end of a 4,000-stage read pipeline", async () => {
    const command = [
      "cat file",
      ...Array<string>(3_998).fill("head -n 1"),
      "wc -l",
    ].join(" | ");
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "unsafe_shell_syntax",
      reason: "wc output is not planned",
    });
  });
});

describe("unpositioned rows", () => {
  it.each([
    ["cat f extra", "text"],
    ["tail f.d | head -2", "d"],
    ["cat file.txt | head -5 | tail -2", "text"],
    ["tail f.d | head -5", "d"],
    ["cat f.d | head | tail -n 2", "d"],
    ["sed -n 10,20p f.d | tail -n 3", "d"],
    ["tail -n 9 f.d | head -n 2", "d"],
    ["tail f.d | head -2 | head -1", "d"],
    ["tail f.d | head -2 | sed -n 1,1p", "d"],
    ["tail -n 3 f.d | head -2 | sed -n 2,2p", "d"],
    ["git show HEAD:f.d | tail | head -2", "d"],
    ["cd X && tail f.d | head -2", "d"],
    ["grep x f.d", "d"],
    ["cat f.d | grep x", "d"],
    ["grep x f.d | head -3", "d"],
    ["sed -n 1,9p f.d | grep x", "d"],
    ["tail f.d | head -2 | grep x", "d"],
  ])("%s plans unpositioned content", async (command, language) => {
    const result = await parseShellSemantic(command);
    assert(result.ok);
    expect(result.value).toEqual({
      kind: "output",
      command,
      output: [unpositionedRows(language)],
    });
    expect(plan(result.value)?.blocks).toEqual([
      {
        id: "0",
        format: { kind: "content", language },
        location: {
          kind: "from-cursor",
          end: { kind: "end-of-output", requiresComplete: true },
          validator: "non-empty",
        },
      },
    ]);
  });

  it.each([
    "tail -n 10 f.d | sed -n 11,12p",
    "head -n 3 f.d | tail | sed -n 5,6p",
    "tail -n 2 f.d | tail -n +5",
    "tail -n 4 f.d | head -3 | head -5 | sed -n 4,5p",
    "tail -n 4 f.d | head -3 | tail -n 2 | tail -n +3",
    "tail -n 4 f.d | head -2 | tail -n 5 | sed -n 3,4p",
    "tail -n 5 f.d | sed -n 2,4p | tail -n +2 | sed -n 3,4p",
    "tail -n 4 f.d | head -2 | nl | sed -n 3,4p",
  ])("%s rejects a slice starting past the row bound", async (command) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "unsafe_shell_syntax",
      reason: "slice selects no lines of its input",
    });
  });

  it.each([
    "cat f.d | head | tail -n 2 | grep -n x",
    "tail f.d | head -2 | grep -n x",
    "grep x f.d | grep -n y",
  ])("%s plans numbered search over unpositioned rows", async (command) => {
    const result = await parseShellSemantic(command);
    assert(result.ok);
    expect(segmentsOf(result.value)).toEqual([unpositionedRows("d", grep)]);
    expect(plan(result.value)?.blocks).toEqual([
      {
        id: "0",
        format: {
          kind: "individual-lines",
          format: {
            kind: "line-number-prefixed",
            format: { kind: "content", language: "d" },
          },
        },
        location: {
          kind: "from-cursor",
          end: { kind: "end-of-output", requiresComplete: true },
          validator: "colon-line-number-prefixed",
        },
      },
    ]);
  });

  it.each([
    ["tail f.d | head -2 | nl", true],
    ["nl f.d | tail | head -2", false],
    ["nl f.d g.d | head -2 | tail -2", true],
    ["nl f.d g.d | tail -n +2 | tail -n +1", false],
  ] as const)(
    "%s plans nl-numbered unpositioned rows",
    async (command, startsAtOne) => {
      const result = await parseShellSemantic(command);
      assert(result.ok);
      expect(segmentsOf(result.value)).toEqual([
        unpositionedRows("d", { ...nl, startsAtOne }),
      ]);
      expect(plan(result.value)?.blocks).toEqual([
        {
          id: "0",
          format: {
            kind: "nl-line-number-prefixed",
            width: nl.width,
            separator: nl.separator,
            format: { kind: "content", language: "d" },
          },
          location: {
            kind: "from-cursor",
            end: { kind: "end-of-output", requiresComplete: true },
          },
        },
      ]);
    },
  );

  it.each([
    ["tail f.d | head -2 && echo done", unpositionedRows("d")],
    [
      "nl f.d | tail -n 3 && echo done",
      fileRows(
        "f.d",
        { type: "tail-count", count: 3 },
        { ...nl, startsAtOne: false },
      ),
    ],
  ] as const)(
    "%s preserves the literal after the rows",
    async (command, rows) => {
      const result = await parseShellSemantic(command);
      assert(result.ok);
      expect(segmentsOf(result.value)).toEqual([rows, literal("done\n")]);
    },
  );
});

describe("argv vs pipeline equivalence", () => {
  it("nl/read forms normalize to the same semantic", async () => {
    const direct = await parseShellSemantic("nl f.d");
    const viaPipe = await parseShellSemantic("cat f.d | nl");
    expect(direct.ok).toBe(true);
    expect(viaPipe.ok).toBe(true);
    assert(direct.ok && viaPipe.ok);
    expect(segmentsOf(direct.value)).toBeDefined();
    expect(segmentsOf(viaPipe.value)).toEqual(segmentsOf(direct.value));
  });

  it("head/read forms normalize to the same semantic", async () => {
    const direct = await parseShellSemantic("head -n 20 README.md");
    const viaPipe = await parseShellSemantic("cat README.md | head -n 20");
    const viaCompact = await parseShellSemantic("cat README.md | head -20");
    expect(direct.ok).toBe(true);
    expect(viaPipe.ok).toBe(true);
    expect(viaCompact.ok).toBe(true);
    assert(direct.ok && viaPipe.ok && viaCompact.ok);
    expect(segmentsOf(direct.value)).toBeDefined();
    expect(segmentsOf(viaPipe.value)).toEqual(segmentsOf(direct.value));
    expect(segmentsOf(viaCompact.value)).toEqual(segmentsOf(direct.value));
  });

  it("sed/read forms normalize to the same semantic", async () => {
    const direct = await parseShellSemantic("sed -n '1,20p' README.md");
    const viaPipe = await parseShellSemantic("cat README.md | sed -n '1,20p'");
    expect(direct.ok).toBe(true);
    expect(viaPipe.ok).toBe(true);
    assert(direct.ok && viaPipe.ok);
    expect(segmentsOf(direct.value)).toBeDefined();
    expect(segmentsOf(viaPipe.value)).toEqual(segmentsOf(direct.value));
  });

  it("rg/search forms normalize to the same semantic", async () => {
    const direct = await parseShellSemantic("rg -n needle README.md");
    const viaPipe = await parseShellSemantic("cat README.md | rg -n needle");
    expect(direct.ok).toBe(true);
    expect(viaPipe.ok).toBe(true);
    assert(direct.ok && viaPipe.ok);
    expect(segmentsOf(direct.value)).toBeDefined();
    expect(segmentsOf(viaPipe.value)).toEqual(segmentsOf(direct.value));
  });

  it("grep/search forms normalize to the same semantic", async () => {
    const direct = await parseShellSemantic("grep -n needle README.md");
    const viaPipe = await parseShellSemantic("cat README.md | grep -n needle");
    expect(direct.ok).toBe(true);
    expect(viaPipe.ok).toBe(true);
    assert(direct.ok && viaPipe.ok);
    expect(segmentsOf(direct.value)).toBeDefined();
    expect(segmentsOf(viaPipe.value)).toEqual(segmentsOf(direct.value));
  });
});

describe("later-stage redirections", () => {
  const output = "output redirection diverts the command output";
  const input = "input redirection replaces the pipeline input";
  const merge = "stderr redirection mixes diagnostics into the output";

  it.each([
    ["cat f.d | head -5 >out", "head", output],
    ["cat f.d | head -5 >>out", "head", output],
    ["cat f.d | head -5 &>out", "head", output],
    ["cat f.d | head -5 >&2", "head", output],
    ["cat f.d | head -5 1>&2", "head", output],
    ["cat f.d | head -5 >out && echo done", "head", output],
    ["git diff | wc -l >out", "wc", output],
    ["git diff | cat >out", "cat", output],
    ["cat f.d | head -5 <g.py", "head", input],
    ["cat f.md | head -5 <g.svg", "head", input],
    ["cat f.d | head -5 <<<text", "head", input],
    ["cat f.d | head -5 2>&1", "head", merge],
    ["cat f.d | grep -n x >out", "grep", output],
  ])("reports the redirect effect in %s", async (command, name, effect) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "redirection_on_read",
      reason: `${name} ${effect}`,
    });
  });

  it.each([
    ["cat f.d | head -5 2>/dev/null", "cat f.d | head -5"],
    ["cat f.d | head -5 2>err", "cat f.d | head -5"],
    ["cat f.d | head -5 3>x", "cat f.d | head -5"],
    ["cat f.d | sed -n 1,3p 2>err", "cat f.d | sed -n 1,3p"],
  ])("preserves the output semantics of %s", async (command, plainCommand) => {
    const redirected = await parseShellSemantic(command);
    const plain = await parseShellSemantic(plainCommand);
    expect(redirected.ok).toBe(true);
    expect(plain.ok).toBe(true);
    assert(redirected.ok && plain.ok);
    expect(withoutCommand(redirected.value)).toEqual(
      withoutCommand(plain.value),
    );
  });
});

describe("redirect effects", () => {
  const output = "output redirection diverts the command output";
  const input = "input redirection replaces the pipeline input";
  const merge = "stderr redirection mixes diagnostics into the output";

  it.each([
    ["cat f.d <g.py", "cat", input],
    ["cat f.d <<<x", "cat", input],
    ["cat f.d >out", "cat", output],
    ["grep -n x f.d >out", "grep", output],
    ["cat f.d &>out", "cat", output],
    ["cat f.d 2>&1 | head -5", "cat", merge],
    ["grep -n x f.d 2>&1", "grep", merge],
    ['cat f.d 2>"$TARGET"', "cat", merge],
    ['cat f.d | head -1 2>"$TARGET"', "head", merge],
    ['grep -n x f.d 2>"$TARGET"', "grep", merge],
    ['git diff 2>"$TARGET"', "git", merge],
    ['echo done 2>"$TARGET" && cat f.d', "echo", merge],
    ['printf "done\\n" 2>"$TARGET" && cat f.d', "printf", merge],
    ['wc -l g.d 2>"$TARGET" && cat f.d', "wc", merge],
    ["cat missing.d 2>/dev//stdout", "cat", merge],
    ["cat missing.d 2>//dev/stdout | head -1", "cat", merge],
    ["cat missing.d 2>/dev/./fd/1 | head -1", "cat", merge],
    ["cat missing.d 2>|/dev//stdout", "cat", merge],
    ["cat f.d 2>/tmp/err", "cat", merge],
    ["cat missing.d 2>/dev/fd/1 | head -1", "cat", merge],
    ["cat f.d 2>/dev/stdout", "cat", merge],
    ["cat f.d | head -1 2>/dev/stdout", "head", merge],
    ["cat f.d 3>&1 2>&3", "cat", output],
    ["cat f.d 2>/proc/self/fd/1", "cat", merge],
    ["echo done 2>/dev/stdout && cat f.d", "echo", merge],
    ["cat f.d 2147483648>out", "cat", output],
    ["cat f.d | head -1 4294967296<g.py", "head", input],
    ["cat f.d | head -1 <&1", "head", input],
    ["cat f.d | head -1 <&01", "head", input],
    ["cat f.d | head -1 1<&1", "head", output],
    ["cat f.d 3>&1", "cat", output],
    ["cat f.d >&out", "cat", output],
    ["cat f.d 3>&01", "cat", output],
    ["cat f.d | head -5 2>&01", "head", merge],
    ["printf 'x\\n' >out && cat f.d", "printf", output],
  ])("reports the redirect effect in %s", async (command, name, effect) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "redirection_on_read",
      reason: `${name} ${effect}`,
    });
  });

  it.each([
    ["bash -c 'cat f.d' >out", "bash", output],
    ["bash -c 'cat f.d | head -1' 1>&2", "bash", output],
    ["bash -c 'cat missing.d | head -1' 2>&1", "bash", merge],
    ["bash -c 'cat f.d 2>/dev/null' >out", "bash", output],
    ["bash -c 'cat missing.d 2>&3' 3>&1", "bash", output],
    ["bash -c 'echo done; cat f.d' >out", "bash", output],
    ["zsh -lc 'cat f.d' >out", "zsh", output],
    ["sh -cl 'cat f.d' >out", "sh", output],
    ["env FOO=bar bash -c 'cat f.d' >out", "env", output],
  ])("checks the outer redirect in %s", async (command, name, effect) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "redirection_on_read",
      reason: `${name} ${effect}`,
    });
  });

  it.each([
    ["python3 -c 'print(1)' >out", unsupportedScript()],
    ["env FOO=bar python3 -c 'print(1)' >out", unsupportedScript()],
    ["env FOO=bar python3 - 2>&1 <<'PY'\nprint(1)\nPY", unsupportedHeredoc],
  ])(
    "rejects interpreter commands with redirects: %s",
    async (command, rejection) => {
      await expect(parseShellSemantic(command)).resolves.toEqual(rejection);
    },
  );

  it("rejects a stdout alias on fd 3 in a cat list member", async () => {
    await expect(
      parseShellSemantic("echo done; cat f.d 3>/dev/stdout"),
    ).resolves.toEqual({
      ok: false,
      code: "redirection_on_read",
      reason: "cat output redirection diverts the command output",
    });
  });

  it.each([
    ["bash -c 'cat f.d 2>/dev/null'", "bash -c 'cat f.d'"],
    ["bash -c 'cat f.d' 2>/dev/null", "bash -c 'cat f.d'"],
    ["cat f.d 2>/dev/null", "cat f.d"],
    ["cat f.d 2>sub/err", "cat f.d"],
    ["cat f.d 2>err | head -3", "cat f.d | head -3"],
    ["grep -n x f.d 2>/dev/null", "grep -n x f.d"],
    ["git diff 2>/dev/null", "git diff"],
    ["cat f.d 2147483647>x", "cat f.d 3>x"],
    ["cat f.d 3>x", "cat f.d"],
    ["echo done 2>/dev/null && cat f.d", "echo done && cat f.d"],
    ["wc -l g.d 2>/dev/null && cat f.d", "wc -l g.d && cat f.d"],
  ])("preserves the output semantics of %s", async (command, plainCommand) => {
    const redirected = await parseShellSemantic(command);
    const plain = await parseShellSemantic(plainCommand);
    expect(redirected.ok).toBe(true);
    expect(plain.ok).toBe(true);
    assert(redirected.ok && plain.ok);
    expect(withoutCommand(redirected.value)).toEqual(
      withoutCommand(plain.value),
    );
  });
});

// ---------------------------------------------------------------------------
// cd + read patterns
// ---------------------------------------------------------------------------

describe("cd && read (should succeed)", () => {
  it("cd foo && cat file.txt → read with path foo/file.txt", async () => {
    const r = await parseShellSemantic("cd foo && cat file.txt");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([fileRows("foo/file.txt")]);
  });

  it("cd dir1 && cd dir2 && cat file.txt → read with path dir1/dir2/file.txt", async () => {
    const r = await parseShellSemantic("cd dir1 && cd dir2 && cat file.txt");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([fileRows("dir1/dir2/file.txt")]);
  });

  it("cd foo && cat f.d | sed -n 1,150p → read with a D output plan", async () => {
    const r = await parseShellSemantic("cd foo && cat f.d | sed -n 1,150p");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(r.value).toMatchObject({
      kind: "output",
      output: [fileRows("foo/f.d", { type: "lines", start: 1, end: 150 })],
    });
    expect(plan(r.value)?.blocks[0]?.format).toEqual({
      kind: "content",
      language: "d",
    });
  });

  it("cd foo && grep -n pat f.d → search with a cd-resolved output plan", async () => {
    const r = await parseShellSemantic("cd foo && grep -n pat f.d");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(r.value).toMatchObject({
      kind: "output",
      output: [fileRows("foo/f.d", all, grep)],
    });
  });

  it.each(["./f.d", "../f.d"])(
    "rejects a cwd-relative git object path under cd: %s",
    async (path) => {
      await expect(
        parseShellSemantic(`cd d && git show HEAD:${path} | grep -n x`),
      ).resolves.toEqual({
        ok: false,
        code: "unsafe_shell_syntax",
        reason: "cwd-relative git object paths under cd are not supported",
      });
    },
  );

  it.each([
    ["cd d && git show HEAD:f.d | grep -n x", gitRows("f.d", all, grep)],
    ["cd X && git show HEAD:p/f.d | grep -n x", gitRows("p/f.d", all, grep)],
    [
      "cd X && git show HEAD:p/f.d | sed -n 1,5p | grep -n x",
      gitRows("p/f.d", { type: "lines", start: 1, end: 5 }, grep),
    ],
  ] as const)(
    "keeps the repo-relative search path in %s",
    async (command, rows) => {
      await expect(parseShellSemantic(command)).resolves.toMatchObject({
        ok: true,
        value: { kind: "output", output: [rows] },
      });
    },
  );

  it("resolves the worktree search path against cd", async () => {
    await expect(
      parseShellSemantic("cd X && grep -n x f.d"),
    ).resolves.toMatchObject({
      ok: true,
      value: { kind: "output", output: [fileRows("X/f.d", all, grep)] },
    });
  });

  it("keeps a wc summary before rows from the cd-resolved file", async () => {
    await expect(
      parseShellSemantic("cd X && wc -l g.d && cat f.d"),
    ).resolves.toMatchObject({
      ok: true,
      value: {
        kind: "output",
        output: [summaryLine(), fileRows("X/f.d")],
      },
    });
  });

  it("resolves a pipeline against the cd directory at the pipeline", async () => {
    const result = await parseShellSemantic("cd x && cat f | head -5 && cd y");
    expect(result).toMatchObject({
      ok: true,
      value: {
        kind: "output",
        output: [fileRows("x/f", { type: "head", count: 5 })],
      },
    });
    assert(result.ok);
    expect(plan(result.value)?.blocks[0]?.document?.filePath).toBe("x/f");
  });

  it.each([
    "cat f && cd",
    "cd x && cat f && cd",
    "cd x && cat f | head -5 && cd",
    "grep -n pat f && cd",
    "git diff && cd",
  ])("rejects the missing cd target in %s", async (command) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "unsafe_shell_syntax",
      reason: "cd target must be a literal path",
    });
  });

  it("cd foo && cat f | sed -n 1,5p && echo done → structured output", async () => {
    await expect(
      parseShellSemantic("cd foo && cat f | sed -n 1,5p && echo done"),
    ).resolves.toMatchObject({
      ok: true,
      value: {
        kind: "output",
        output: [
          fileRows("foo/f", { type: "lines", start: 1, end: 5 }),
          literal("done\n"),
        ],
      },
    });
  });

  it.each([
    ["cd /a && cd /b && cat f", "/b/f"],
    ["cd /a && cat /abs/f", "/abs/f"],
    ["cd x && cat /abs/f", "/abs/f"],
  ])("%s → read with absolute path %s", async (command, filePath) => {
    await expect(parseShellSemantic(command)).resolves.toMatchObject({
      ok: true,
      value: { kind: "output", output: [fileRows(filePath)] },
    });
  });
});

describe("cd && read (should reject)", () => {
  it.each(["git diff && cat f", "cat f && git diff", "diff a b && cat f"])(
    "rejects the diff output in %s",
    async (command) => {
      await expect(parseShellSemantic(command)).resolves.toEqual({
        ok: false,
        code: "unsupported_command",
        reason: "diff output cannot be combined with other list output",
      });
    },
  );

  it("rejects a git-object read under cd", async () => {
    await expect(
      parseShellSemantic("cd X && git show HEAD:f"),
    ).resolves.toEqual({
      ok: false,
      code: "unsafe_shell_syntax",
      reason: "git object paths are not relative to cd",
    });
  });

  it("rejects a numbered git-object read under cd", async () => {
    await expect(
      parseShellSemantic("cd x && git show HEAD:x.svg | nl -ba | sed -n 1,20p"),
    ).resolves.toMatchObject({
      ok: false,
      reason: "git object paths are not relative to cd",
    });
  });

  it("cd foo && echo hello → reject (echo is not a read command)", async () => {
    const r = await parseShellSemantic("cd foo && echo hello");
    expect(r.ok).toBe(false);
  });

  it.each([
    ["cd x && git show HEAD:f", "git object paths are not relative to cd"],
    ["cd x && cat f | wc -l", "wc output is not planned"],
    [
      "cd x && git diff | cat && echo y",
      "diff output cannot be combined with other list output",
    ],
  ])("%s → reject with reason %s", async (command, reason) => {
    await expect(parseShellSemantic(command)).resolves.toMatchObject({
      ok: false,
      reason,
    });
  });

  it("cd foo && cat file.txt && echo done → structured-output (echo is recognized)", async () => {
    const r = await parseShellSemantic("cd foo && cat file.txt && echo done");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(r.value.kind).toBe("output");
  });
});

// ---------------------------------------------------------------------------
// cd newline-separated (bare \n treated same as &&)
// ---------------------------------------------------------------------------

describe("cd newline-separated read (should succeed)", () => {
  it("cd dir\\ncat file.md → same as cd dir && cat file.md", async () => {
    const r = await parseShellSemantic("cd dir\ncat file.md");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([fileRows("dir/file.md")]);
  });

  it("cd a\\ncd b\\ncat x.md → resolves to a/b/x.md", async () => {
    const r = await parseShellSemantic("cd a\ncd b\ncat x.md");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([fileRows("a/b/x.md")]);
  });
});

describe("cd newline-separated read (should reject)", () => {
  it("cd dir\\necho x → reject (echo not a read command)", async () => {
    const r = await parseShellSemantic("cd dir\necho x");
    expect(r.ok).toBe(false);
  });

  it("unknown_cmd arg\\nunknown2 arg → reject (unsupported multiline)", async () => {
    const r = await parseShellSemantic("unknown_cmd arg\nunknown2 arg");
    expect(r.ok).toBe(false);
  });
});

describe("concatenated rows", () => {
  it.each([
    ["cat a.d b.d", "d", [unpositionedRows("d")]],
    ["cat -- a.d b.d", "d", [unpositionedRows("d")]],
    ["cat a.d && cat b.d", "d", [fileRows("a.d"), fileRows("b.d")]],
    ["cat a.d; cat b.d", "d", [fileRows("a.d"), fileRows("b.d")]],
    ["cat a.md\ncat b.md", "markdown", [fileRows("a.md"), fileRows("b.md")]],
    ["cat a.md && cat b.md", "markdown", [fileRows("a.md"), fileRows("b.md")]],
    ["git show HEAD:f && cat f", "text", [gitRows("f"), fileRows("f")]],
    ["cat f && git show HEAD:f", "text", [fileRows("f"), gitRows("f")]],
    ["git show HEAD:a.d && cat b.d", "d", [gitRows("a.d"), fileRows("b.d")]],
  ] as const)(
    "%s plans one content block",
    async (command, language, output) => {
      const result = await parseShellSemantic(command);
      assert(result.ok);
      expect(segmentsOf(result.value)).toEqual(output);
      expect(plan(result.value)?.blocks).toEqual([
        {
          id: "0",
          format: { kind: "content", language },
          location: {
            kind: "from-cursor",
            end: { kind: "end-of-output", requiresComplete: true },
            validator: "non-empty",
          },
        },
      ]);
    },
  );

  it.each([
    ["nl -ba a.d b.d", nl],
    ["cat -n a.d b.d", numberedCat],
    ["cat a.d b.d | grep -n x", grep],
  ] as const)("%s numbers unpositioned rows", async (command, numbering) => {
    const result = await parseShellSemantic(command);
    assert(result.ok);
    expect(segmentsOf(result.value)).toEqual([
      unpositionedRows("d", numbering),
    ]);
  });

  const mixedNlRuns = {
    kind: "nl-runs",
    width: 6,
    separator: "\t",
    runs: [
      { kind: "content", language: "d" },
      { kind: "content", language: "python" },
    ],
  };

  it.each([
    ["nl -ba a.d && nl -ba b.d", "d"],
    ["nl -ba a.d && nl -ba b.py", "python"],
    ["cat -n a.d && cat -n b.py", "python"],
    ["nl a.d && cat -n b.py", "python"],
    ["nl -ba a.d | tail -3 && nl b.py", "python"],
    ["nl a.d | head -3 && nl b.py", "python"],
    ["nl a.d && nl b.py | head -3", "python"],
  ])("%s plans one numbered-runs block", async (command, secondLanguage) => {
    const result = await parseShellSemantic(command);
    assert(result.ok);
    expect(plan(result.value)?.blocks).toEqual([
      {
        id: "0",
        format: {
          ...mixedNlRuns,
          runs: [
            { kind: "content", language: "d" },
            { kind: "content", language: secondLanguage },
          ],
        },
        location: {
          kind: "from-cursor",
          end: { kind: "end-of-output", requiresComplete: true },
        },
      },
    ]);
  });

  it("plans mixed cat and nl runs before a literal", async () => {
    const result = await parseShellSemantic(
      "nl -ba a.d && cat -n b.py && echo done",
    );
    assert(result.ok);
    expect(plan(result.value)?.blocks).toEqual([
      {
        id: "0",
        format: mixedNlRuns,
        location: {
          kind: "from-cursor",
          end: { kind: "before-block", blockId: "1" },
        },
      },
      {
        id: "1",
        format: { kind: "content", language: "shell-output" },
        location: { kind: "unique-literal", text: "done\n", include: "self" },
      },
    ]);
  });

  it.each([
    ["cat -n a.d && nl b.py", "leading padding"],
    ["cat -n a.d && nl -ba b.py", "a section delimiter"],
    ["cat -n a.d && nl b.py && echo done", "leading padding before a literal"],
    [
      "nl a.d && cat -n b.py && nl c.d",
      "an unnumbered row after the middle member",
    ],
  ])("rejects %s, whose next member can hide %s", async (command) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "unsupported_command",
      reason:
        "nl-numbered output that may end without a newline cannot precede numbered output that may begin with an unnumbered row",
    });
  });

  it("uses the next block ID for the literal after concatenated rows", async () => {
    const result = await parseShellSemantic("cat a.d && cat b.d && echo done");
    assert(result.ok);
    expect(plan(result.value)?.blocks).toEqual([
      {
        id: "0",
        format: { kind: "content", language: "d" },
        location: {
          kind: "from-cursor",
          end: { kind: "before-block", blockId: "1" },
          validator: "non-empty",
        },
      },
      {
        id: "1",
        format: { kind: "content", language: "shell-output" },
        location: { kind: "unique-literal", text: "done\n", include: "self" },
      },
    ]);
  });

  it("keeps document metadata on a Git object before a literal", async () => {
    const result = await parseShellSemantic(
      "git show HEAD:f | sed -n 1,2p && echo done",
    );
    assert(result.ok);
    expect(segmentsOf(result.value)).toEqual([
      gitRows("f", { type: "lines", start: 1, end: 2 }),
      literal("done\n"),
    ]);
    expect(plan(result.value)?.blocks[0]?.document).toEqual({
      filePath: "f",
      preview: false,
    });
  });

  it("accepts numbered Git object rows before a literal", async () => {
    const result = await parseShellSemantic(
      "git show HEAD:f | nl && echo done",
    );
    assert(result.ok);
    expect(segmentsOf(result.value)).toEqual([
      gitRows("f", all, nl),
      literal("done\n"),
    ]);
  });

  it.each([
    ["cat a.d b.py", "concatenated rows have different languages: d, python"],
    [
      "cat a.d && cat b.py",
      "concatenated rows have different languages: d, python",
    ],
    [
      "cat README.md package.json",
      "concatenated rows have different languages: markdown, json",
    ],
    [
      "cat a.d | grep -n x && cat b.d",
      "search rows cannot be concatenated with file rows",
    ],
    [
      "nl a.d && nl b.py | tail -3",
      "nl-numbered output that does not start at number 1 cannot follow other numbered output",
    ],
    [
      "nl -w 3 a.d && nl b.py",
      "nl-numbered outputs with different gutters cannot be concatenated",
    ],
    [
      "cd . && nl -ba f.svg | sed -n 1,20p && cat empty",
      "nl-numbered rows cannot be concatenated with file rows",
    ],
    [
      "echo same && cat a && echo same",
      "shell output steps do not define an unambiguous output plan",
    ],
  ])("rejects %s", async (command, reason) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "unsupported_command",
      reason,
    });
  });

  it("rejects multiple head operands", async () => {
    await expect(
      parseShellSemantic("head -n 2 a.d b.d"),
    ).resolves.toMatchObject({
      ok: false,
      code: "multiple_paths",
    });
  });

  it("reports the invalid sed range in a list member", async () => {
    await expect(
      parseShellSemantic("cat a.d && sed -n 5,1p b.d"),
    ).resolves.toEqual({
      ok: false,
      code: "invalid_range",
      reason: "sed end line must be >= start line: 5,1p",
    });
  });
});

// ---------------------------------------------------------------------------
// echo as a literal anchor in lists (R6)
// ---------------------------------------------------------------------------

describe("echo in lists (R6: unified classifier)", () => {
  it("plans output from a pipeline followed by conditional echo", async () => {
    const command = "cat f | grep x | head && echo done";
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: true,
      value: {
        kind: "output",
        command,
        output: [
          {
            kind: "rows",
            source: { kind: "unpositioned", language: "text" },
            numbering: null,
          },
          { kind: "literal", text: "done\n" },
        ],
      },
    });
  });
  it("echo x && cat file.md → structured-output with literal + content blocks", async () => {
    const r = await parseShellSemantic('echo "hello" && cat file.md');
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(r.value.kind).toBe("output");
    const p = plan(r.value);
    expect(p?.blocks).toHaveLength(2);
    expect(p?.blocks[0]?.location.kind).toBe("unique-literal");
    expect(p?.blocks[1]?.location.kind).toBe("from-cursor");
  });

  it("echo x\\ncat file.md → structured-output (newline-separated)", async () => {
    const r = await parseShellSemantic("echo x\ncat file.md");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(r.value.kind).toBe("output");
    const p = plan(r.value);
    expect(p?.blocks).toHaveLength(2);
    expect(p?.blocks[0]?.location.kind).toBe("unique-literal");
  });

  it("echo a b c\\ncat file.md → args joined with spaces in literal text", async () => {
    const r = await parseShellSemantic("echo a b c\ncat file.md");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(r.value.kind).toBe("output");
    expect(segmentsOf(r.value)).toEqual([
      literal("a b c\n"),
      fileRows("file.md"),
    ]);
  });

  it.each([
    ['echo "--- a.md ---" && cat a.md', "--- a.md ---\n", "a.md"],
    ["echo -n x && cat a.md", "x", "a.md"],
    ["echo -n x\ncat file.md", "x", "file.md"],
  ])("plans literal and file rows for %s", async (command, text, file) => {
    const r = await parseShellSemantic(command);
    assert(r.ok);
    expect(r.value.kind).toBe("output");
    expect(segmentsOf(r.value)).toEqual([literal(text), fileRows(file)]);
  });

  it("rejects escape-enabled echo in a list", async () => {
    await expect(parseShellSemantic("echo -e x && cat a.md")).resolves.toEqual(
      unsupportedScript("unsupported command in list: echo"),
    );
  });

  it("rejects path-qualified echo in a list", async () => {
    await expect(
      parseShellSemantic("/bin/echo --help && cat a.md"),
    ).resolves.toEqual(unsupportedScript("unsupported command in list: echo"));
  });

  it("echo $VAR\\ncat file.md → reject (dynamic value)", async () => {
    const r = await parseShellSemantic("echo $VAR\ncat file.md");
    expect(r.ok).toBe(false);
  });

  it("cd dir && echo x && cat file.md → cd-resolved structured-output", async () => {
    const r = await parseShellSemantic("cd dir && echo x && cat file.md");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(r.value.kind).toBe("output");
    expect(segmentsOf(r.value)).toEqual([
      literal("x\n"),
      fileRows("dir/file.md"),
    ]);
    expect(segmentsOf(r.value)).toHaveLength(2);
  });

  it("cd dir\\necho x\\ncat file.md → same via newline path", async () => {
    const r = await parseShellSemantic("cd dir\necho x\ncat file.md");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(r.value.kind).toBe("output");
    expect(segmentsOf(r.value)).toEqual([
      literal("x\n"),
      fileRows("dir/file.md"),
    ]);
  });

  it("cd dir && echo x → reject (no read-file step)", async () => {
    const r = await parseShellSemantic("cd dir && echo x");
    expect(r.ok).toBe(false);
  });
});

// ---------------------------------------------------------------------------
// Accepted heredoc write forms
// ---------------------------------------------------------------------------

describe("heredoc writes", () => {
  it("accepts a write after a semicolon and escaped line break", async () => {
    const command = "cd d; \\\ncat > f.md <<A\nx\nA";
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: true,
      value: { kind: "write", command, output: undefined },
    });
  });

  it("accepts standalone literal assignment setup before a Markdown heredoc write", async () => {
    const command = "X=1\ncat >f.md <<'EOF'\n# Title\nEOF";
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: true,
      value: { kind: "write", command, output: undefined },
    });
    const parsed = await loadParsedShellDocument(command);
    assert(parsed.ok);
    expect(
      buildFlowSourceTree(analyzeShellDocument(parsed.document, toolOutput)),
    ).toMatchObject({
      text: command,
      segments: [
        { kind: "text" },
        {
          kind: "embed",
          content: { language: "markdown", text: "# Title" },
          presentation: { kind: "rich" },
        },
        { kind: "text" },
      ],
    });
  });

  it.each([
    "CDPATH=/\ncd tmp\ncat >b <<B\ny\nB\nls -l b && sed -n '1,2p' b",
    "PATH=/x\ncat >b <<B\ny\nB",
    "LC_MEASUREMENT=C\ncat >b <<B\ny\nB",
  ])(
    "rejects Bash special variables in leading writer setup in %j",
    async (source) => {
      await expect(parseShellSemantic(source)).resolves.toEqual({
        ok: false,
        code: "invalid_heredoc",
        reason:
          "only leading setup commands are supported before a heredoc write",
      });
    },
  );

  it.each([
    "X=$(pwd)",
    "X+=x",
    "X+=",
    "X[$(pwd)]=1",
    "X[0]=1",
    "X=~",
    "X=a:~",
    "X=a:~+/dir",
    "X='a':~",
    "X=(one two)",
    "X=$HOME",
    "X=$((1+2))",
  ])("rejects %s as standalone heredoc write setup", async (assignment) => {
    const command = assignment + "\ncat >f.md <<'EOF'\n# Title\nEOF";
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "invalid_heredoc",
      reason:
        "only leading setup commands are supported before a heredoc write",
    });
  });

  it.each([
    "X='~'",
    "X=a:'~'",
    'X="a:~"',
    "X=a:\\~",
    "X=a\\:~",
    'X=a:~""',
    "X=x~",
    "X=",
  ])(
    "accepts %s as literal standalone heredoc write setup",
    async (assignment) => {
      const command = assignment + "\ncat >f.md <<'EOF'\n# Title\nEOF";
      await expect(parseShellSemantic(command)).resolves.toEqual({
        ok: true,
        value: { kind: "write", command, output: undefined },
      });
    },
  );

  it.each([
    ">\nf X=1 cat <<A\nx\nA",
    "cat >\nf",
    "cat <<<\nz",
    "<<<\nz X=1 Y=2 cat > a.md <<A\nx\nA",
  ])("rejects a folded redirect in %j without throwing", async (command) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "unsafe_shell_syntax",
      reason: "shell parser rejected syntax: word_boundary",
    });
  });

  it.each([
    "2>out \\\nX=1 Y=2 cat > a.md <<A\nx\nA",
    "X=1 \\\r\nY=2 cat > a.md <<A\r\nx\r\nA",
    "X=$(\nfoo\n) cat > a.md <<A\nx\nA",
    "X='a\nb' cat > a.md <<A\nx\nA",
    "cat > 'a\nb' <<A\nx\nA",
    "cd d &&\ncat > a.md <<A\nx\nA",
    "X=1 # c\nY=2 cat > a.md <<A\nx\nA",
  ])(
    "preserves heredoc writes with valid multiline syntax in %j",
    async (command) => {
      await expect(parseShellSemantic(command)).resolves.toEqual({
        ok: true,
        value: { kind: "write", command, output: undefined },
      });
    },
  );

  it("preserves a heredoc write with a trailing timed multiline subshell", async () => {
    const command = "cat > a.md <<A\nx\nA\ntime (\n:\n)";
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: true,
      value: { kind: "write", command, output: undefined },
    });
  });

  it.each([
    "/bin/cd d\ncat >a <<A\nx\nA",
    "cat >a <<A\nx\nA\n/bin/cd d\ncat >b <<B\ny\nB\nls -l b && sed -n '1,2p' b",
  ])(
    "rejects an explicit cd pathname as writer setup in %j",
    async (source) => {
      await expect(parseShellSemantic(source)).resolves.toEqual({
        ok: false,
        code: "invalid_heredoc",
        reason:
          "only leading setup commands are supported before a heredoc write",
      });
    },
  );

  it("rejects a phantom writer exposed by a joined heredoc body line", async () => {
    const source =
      "cat >a <<A\nx\\\nA\ncat >b <<A\ny\nA\nls -l b && sed -n '1,2p' b";
    await expect(parseShellSemantic(source)).resolves.toEqual({
      ok: false,
      code: "invalid_heredoc",
      reason: "shell parser rejected heredoc: terminator_mismatch",
    });
    const quoted = source.replace("<<A", "<<'A'");
    await expect(parseShellSemantic(quoted)).resolves.toEqual({
      ok: true,
      value: {
        kind: "write",
        command: quoted,
        output: [
          summaryLine(),
          fileRows("b", { type: "lines", start: 1, end: 2 }),
        ],
      },
    });
  });

  it.each(["a|b|c\n", "a|b|c;"])(
    "rejects a pipeline as setup before a heredoc write after %j",
    async (prefix) => {
      await expect(
        parseShellSemantic(prefix + "cat > f.md <<A\nx\nA"),
      ).resolves.toEqual({
        ok: false,
        code: "invalid_heredoc",
        reason:
          "only leading setup commands are supported before a heredoc write",
      });
    },
  );

  it("rejects dynamic setup between heredoc writers after normalising a fold", async () => {
    const command =
      "cat > a.md <<A\nx\nA\nX=1 Y=$(printf x)\ncat > b.py <<B\nprint(1)\nB";
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "invalid_heredoc",
      reason:
        "only leading setup commands are supported before a heredoc write",
    });
  });

  it.each([
    "cat >café.md <<EOF",
    "cat >漢字.md <<EOF",
    "cat >🧪.md <<EOF",
    "cat > README.md <<EOF",
    "cat <<'EOF' > README.md",
    "tee f.md <<'EOF'",
    "tee -a f.md 1>/dev/null <<'EOF'",
    "X=1 cat > f.md <<'EOF'",
    "cd d && cat > f.md <<'EOF'",
    "mkdir -p a && mkdir -p b && cat > d/f.md <<'EOF'",
  ])("classifies %s as a write with no output plan", async (header) => {
    const command = `${header}\n# Title\nEOF`;
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: true,
      value: { kind: "write", command, output: undefined },
    });
  });

  it.each([
    "cat a > f.md <<'EOF'",
    "cat 2147483648>out.md <<'EOF'",
    "cat >/dev/null <<'EOF'",
    "tee a.md \"$f\" <<'EOF'",
  ])(
    "rejects %s when the flow does not establish a file write",
    async (header) => {
      await expect(
        parseShellSemantic(`${header}\n# Title\nEOF`),
      ).resolves.toEqual({
        ok: false,
        code: "unsupported_command",
        reason: "unsupported heredoc command",
      });
    },
  );

  it("rejects a non-setup command before a heredoc write as invalid_heredoc", async () => {
    await expect(
      parseShellSemantic("echo x && cat > f.md <<'EOF'\n# Title\nEOF"),
    ).resolves.toMatchObject({
      ok: false,
      code: "invalid_heredoc",
    });
  });

  it("rejects a command after the heredoc delimiter in the header", async () => {
    await expect(
      parseShellSemantic("cat > f.md <<'EOF' && echo x\n# Title\nEOF"),
    ).resolves.toMatchObject({
      ok: false,
    });
  });

  it("plans readback of tee's overflow operand as a numeric file", async () => {
    const command =
      "tee out.md 2147483648>/dev/null <<'EOF'\n# Title\nEOF\nls -l 2147483648 && sed -n '1,2p' 2147483648";
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: true,
      value: {
        kind: "write",
        command,
        output: [
          summaryLine(),
          fileRows("2147483648", { type: "lines", start: 1, end: 2 }),
        ],
      },
    });
  });

  it.each([
    [
      "tee a.md f.md >/dev/null",
      [summaryLine(), fileRows("f.md", { type: "lines", start: 1, end: 2 })],
    ],
    ["tee a.md >/dev/null", undefined],
    ["tee f.md", undefined],
  ])(
    "plans readback of f.md after %s only when it is a file sink and stdout is suppressed",
    async (writer, output) => {
      const command = `${writer} <<'EOF'\n# Title\nEOF\nls -l f.md && sed -n '1,2p' f.md`;
      await expect(parseShellSemantic(command)).resolves.toEqual({
        ok: true,
        value: { kind: "write", command, output },
      });
    },
  );

  it.each([
    ["cd sub && cat >f.md", "f.md", "sub/f.md"],
    ["cd sub && tee f.md >/dev/null", "f.md", "sub/f.md"],
    ["cd sub\ntee f.md >/dev/null", "f.md", "sub/f.md"],
    ["cd sub && cd nested && cat >f.md", "f.md", "sub/nested/f.md"],
    ["cd /output && cat >/output/f.md", "f.md", "/output/f.md"],
    ["cd /output && cat >f.md", "/output/f.md", "/output/f.md"],
    ["cd /output/ && cat >f.md", "/output/f.md", "/output/f.md"],
    ["cd /x/nested/.. && cat >f.md", "/x/f.md", "/x/f.md"],
  ])(
    "plans readback of %s using %s at %s",
    async (writer, readPath, filePath) => {
      const command = `${writer} <<'EOF'\n# Title\nEOF\nls -l ${readPath} && sed -n '1,2p' ${readPath}`;
      await expect(parseShellSemantic(command)).resolves.toEqual({
        ok: true,
        value: {
          kind: "write",
          command,
          output: [
            summaryLine(),
            fileRows(filePath, { type: "lines", start: 1, end: 2 }),
          ],
        },
      });
    },
  );

  it.each([
    ["/output", "f.md", "/output/f.md", "/output/f.md"],
    ["/output/", "f.md", "/output/f.md", "/output/f.md"],
    ["/x/.", "f.md", "/x/f.md", "/x/f.md"],
    ["/x/nested/..", "f.md", "/x/f.md", "/x/f.md"],
    ["/a/b", "/a//b/f.md", "/a/./b/f.md", "/a/b/f.md"],
  ])(
    "matches a heredoc sink in %s written as %s and read as %s and %s",
    async (directory, sink, listing, readback) => {
      const command = `cat >${sink} <<EOF\n# Title\nEOF\nls -l ${listing} && sed -n '1,2p' ${readback}`;
      await expect(
        parseShellSemantic(command, {
          agentCwd: undefined,
          workdir: directory,
        }),
      ).resolves.toEqual({
        ok: true,
        value: {
          kind: "write",
          command,
          output: [
            summaryLine(),
            fileRows(readback, { type: "lines", start: 1, end: 2 }),
          ],
        },
      });
    },
  );

  it("keeps a heredoc readback plain when matching would remove a parent segment", async () => {
    const command =
      "cat >link/../f.md <<EOF\n# Title\nEOF\nls -l f.md && sed -n '1,2p' f.md";
    await expect(
      parseShellSemantic(command, { agentCwd: undefined, workdir: "/r" }),
    ).resolves.toEqual({
      ok: true,
      value: { kind: "write", command, output: undefined },
    });
  });

  it("rejects unsupported cd options before a heredoc write", async () => {
    await expect(
      parseShellSemantic("cd -P sub && cat >f.md <<'EOF'\n# Title\nEOF"),
    ).resolves.toMatchObject({ ok: false, code: "unsupported_option" });
  });

  it.each([
    ["sed", "sed -n '1,2p' README.md <<EOF\nignored\nEOF"],
    ["git diff", "git diff --no-index - README.md <<EOF\nold contents\nEOF"],
  ] as const)(
    "rejects a heredoc on %s before read or diff lowering",
    async (_commandName, command) => {
      await expect(parseShellSemantic(command)).resolves.toEqual({
        ok: false,
        code: "unsupported_command",
        reason: "unsupported heredoc command",
      });
    },
  );
});

describe("plain-context heredoc flow", () => {
  // These toy headers mirror the flow harness. Setup chains and wrappers
  // are covered separately because they have their own semantic policy.
  // Omit cat-late-file-operand, cat-fd0-replaced, cat-dup-stdin, and
  // tee-late-operand because their headers fail parsing or source tree construction.
  it.each([
    ["cat >note.md <<'EOF'", "markdown", true],
    ["X=1 cat >note.md <<'EOF'", "markdown", true],
    ["cat - >note.md <<'EOF'", "markdown", true],
    ["cat a >note.md <<'EOF'", "text", false],
    ["cat -n >f.md <<'EOF'", "text", false],
    ["cat >/dev/null <<'EOF'", "text", false],
    ["cat <<'EOF' >&2", "text", false],
    ["cat 2>note.md 1>&2 <<'EOF'", "markdown", true],
    ["cat 1>&2 2>note.md <<'EOF'", "text", false],
    ["tee note.md >/dev/null <<'EOF'", "markdown", true],
    ["X=1 tee note.md >/dev/null <<'EOF'", "markdown", true],
    ["tee -a f.md 1>/dev/null <<'EOF'", "markdown", true],
    ["tee note.md >|/dev/null <<'EOF'", "markdown", true],
    ["tee a.md b.py >/dev/null <<'EOF'", "text", true],
    ["tee note.md other.md >/dev/null <<'EOF'", "markdown", true],
    ["tee note.md >other.py <<'EOF'", "text", true],
    ["tee a.md log.txt >/dev/null <<'EOF'", "markdown", true],
    ["tee note.md \"$TARGET\" >/dev/null <<'EOF'", "markdown", false],
    ["tee >f.py <<'EOF'", "python", true],
    ["tee out.json >/dev/null <<'EOF'", "json", true],
    ["tee out.py >/dev/null <<'EOF'", "python", true],
    ["tee out.sh >/dev/null <<'EOF'", "bash", true],
    ["tee out.yaml >/dev/null <<'EOF'", "yaml", true],
    ["cat 2>f.py 1>&2 <<'EOF'", "python", true],
    ["cat 1>&2 2>f.py <<'EOF'", "text", false],
    ["cat >x.svg <<'EOF'", "xml", true],
    ["tee x.svg >/dev/null <<'EOF'", "xml", true],
    ["python <<'EOF'", "python", false],
    ["python3 - <<PY > out.json\nprint(1)\nPY", "python", false],
  ] as const)(
    "routes %s to %s and reports write=%s",
    async (header, language, write) => {
      const command = header.includes("\n")
        ? header
        : `${header}\n# Title\n- a\nEOF`;
      const parsed = await loadParsedShellDocument(command);
      assert(parsed.ok);
      const source = analyzeShellDocument(
        parsed.document,
        toolOutput,
      ).sources.find(({ origin }) => origin.construct === "heredoc-body");
      assert(source);

      const tree = buildFlowSourceTree(
        analyzeShellDocument(parsed.document, toolOutput),
      );
      const embed = tree.segments.find(
        (segment) =>
          segment.kind === "embed" &&
          segment.origin?.construct === "heredoc-body",
      );
      assert(embed?.kind === "embed");
      expect(embed.content.language).toBe(language);
      expect(embed.content.language).toBe(
        resolveFlowLanguage(source.sinks).language,
      );
      expect(embed.presentation).toEqual(
        language === "text" || language === "bash"
          ? undefined
          : { kind: "rich" },
      );

      const result = await parseShellSemantic(command);
      const classifiedWrite = result.ok && result.value.kind === "write";
      expect(classifiedWrite).toBe(write);
      expect(classifiedWrite).toBe(isFileWriteFlow(source.sinks));
    },
  );
});

// ---------------------------------------------------------------------------
// sh -c/-lc wrapper unwrapping (Codex commandExecution wraps commands this way)
// ---------------------------------------------------------------------------

describe("shell -c/-lc wrapper unwrapping", () => {
  it("sh -c 'cat README.md' → read", async () => {
    const r = await parseShellSemantic("sh -c 'cat README.md'");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([fileRows("README.md")]);
  });

  it("sh -c 'head -n 10 src/main.ts' → read with head range", async () => {
    const r = await parseShellSemantic("sh -c 'head -n 10 src/main.ts'");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([
      fileRows("src/main.ts", { type: "head", count: 10 }),
    ]);
  });

  it("bash -c 'cat README.md' → read", async () => {
    const r = await parseShellSemantic("bash -c 'cat README.md'");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([fileRows("README.md")]);
  });

  it("keeps a terminal Bash-wrapper semicolon as unsupported wrapper structure", async () => {
    await expect(
      parseShellSemantic("bash -c 'cat README.md';"),
    ).resolves.toEqual({
      ok: false,
      code: "unsupported_command",
      reason: "unsupported shell wrapper structure",
    });
  });

  it("zsh -c 'cat README.md' → read", async () => {
    const r = await parseShellSemantic("zsh -c 'cat README.md'");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([fileRows("README.md")]);
  });

  it("zsh -lc 'cat README.md' → read (login shell flag)", async () => {
    const r = await parseShellSemantic("zsh -lc 'cat README.md'");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([fileRows("README.md")]);
  });

  it("/bin/bash -c 'cat README.md' → read (absolute path)", async () => {
    const r = await parseShellSemantic("/bin/bash -c 'cat README.md'");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([fileRows("README.md")]);
  });

  it("/bin/zsh -lc 'sed -n '1,10p' Cargo.toml' → read", async () => {
    const r = await parseShellSemantic(
      `/bin/zsh -lc "sed -n '1,10p' Cargo.toml"`,
    );
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([
      fileRows("Cargo.toml", { type: "lines", start: 1, end: 10 }),
    ]);
  });

  it("/run/current-system/sw/bin/zsh -c 'cat README.md' → read (NixOS path)", async () => {
    const r = await parseShellSemantic(
      "/run/current-system/sw/bin/zsh -c 'cat README.md'",
    );
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([fileRows("README.md")]);
  });

  it("/nix/store/abc-bash-5.2/bin/bash -lc 'head -n 5 file.ts' → read (Nix store path)", async () => {
    const r = await parseShellSemantic(
      "/nix/store/abc-bash-5.2/bin/bash -lc 'head -n 5 file.ts'",
    );
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([
      fileRows("file.ts", { type: "head", count: 5 }),
    ]);
  });
});

describe("wrapped inline script execution", () => {
  it.each([
    `bash -lc 'python3 -c "print(1)"'`,
    `zsh -lc 'node -e "console.log(1)"'`,
    `bash -lc 'python3 -c "print(1)"' >/tmp/outer.log`,
    `zsh -lc 'node -e "console.log(1)"' >/tmp/outer.log`,
  ])(
    "rejects an inline interpreter inside a shell wrapper: %s",
    async (command) => {
      await expect(parseShellSemantic(command)).resolves.toEqual(
        unsupportedScript(),
      );
    },
  );
});

// ---------------------------------------------------------------------------
// Rejected forms
// ---------------------------------------------------------------------------

describe("rejected forms", () => {
  it("substitution: cat $(pwd)/README.md → reject", async () => {
    const r = await parseShellSemantic("cat $(pwd)/README.md");
    expect(r.ok).toBe(false);
  });

  it("variable: cat $FILE → reject", async () => {
    const r = await parseShellSemantic("cat $FILE");
    expect(r.ok).toBe(false);
  });

  it('variable: cat "$FILE" → reject', async () => {
    const r = await parseShellSemantic('cat "$FILE"');
    expect(r.ok).toBe(false);
  });

  it('variable: head -n 5 "$FILE" → reject', async () => {
    const r = await parseShellSemantic('head -n 5 "$FILE"');
    expect(r.ok).toBe(false);
  });

  it("redirection on read: cat README.md > out.txt → reject (redirection_on_read)", async () => {
    await expect(
      parseShellSemantic("cat README.md > out.txt"),
    ).resolves.toEqual({
      ok: false,
      code: "redirection_on_read",
      reason: "cat output redirection diverts the command output",
    });
  });

  it("invalid range: sed -n '20,10p' README.md → reject (invalid_range)", async () => {
    const r = await parseShellSemantic("sed -n '20,10p' README.md");
    expect(r.ok).toBe(false);
    if (r.ok) return;
    expect(r.code).toBe("invalid_range");
  });

  it("wc file.txt → reject (no precise read semantic)", async () => {
    const r = await parseShellSemantic("wc file.txt");
    expect(r.ok).toBe(false);
  });

  it("head -0 README.md → reject (zero count is invalid)", async () => {
    const r = await parseShellSemantic("head -0 README.md");
    expect(r.ok).toBe(false);
  });

  it("head -n0 README.md → reject (zero count is invalid)", async () => {
    const r = await parseShellSemantic("head -n0 README.md");
    expect(r.ok).toBe(false);
  });

  it("tail -0 README.md → reject (zero count is invalid)", async () => {
    const r = await parseShellSemantic("tail -0 README.md");
    expect(r.ok).toBe(false);
  });

  it("tail -n0 README.md → reject (zero count is invalid)", async () => {
    const r = await parseShellSemantic("tail -n0 README.md");
    expect(r.ok).toBe(false);
  });

  it("variable in heredoc: cat <<EOF > $FILE\\nhello\\nEOF → reject", async () => {
    const r = await parseShellSemantic("cat <<EOF > $FILE\nhello\nEOF");
    expect(r.ok).toBe(false);
  });
});

// ---------------------------------------------------------------------------
// git diff / git show / git log -p / diff binary (ShellDiffSemantic)
// ---------------------------------------------------------------------------

describe("git diff commands (should succeed as diff)", () => {
  it("git diff → diff", async () => {
    const r = await parseShellSemantic("git diff");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([diff()]);
  });

  it("git diff HEAD~1 → diff", async () => {
    const r = await parseShellSemantic("git diff HEAD~1");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([diff()]);
  });

  it("git diff --cached → diff", async () => {
    const r = await parseShellSemantic("git diff --cached");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([diff()]);
  });

  it("git diff --staged → diff", async () => {
    const r = await parseShellSemantic("git diff --staged");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([diff()]);
  });

  it("git diff branch1..branch2 → diff", async () => {
    const r = await parseShellSemantic("git diff branch1..branch2");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([diff()]);
  });

  it("git show abc123 → diff", async () => {
    const r = await parseShellSemantic("git show abc123");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([diff()]);
  });

  it("git log -p -1 → diff", async () => {
    const r = await parseShellSemantic("git log -p -1");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([diff()]);
  });

  it("git log --patch -1 → diff", async () => {
    const r = await parseShellSemantic("git log --patch -1");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([diff()]);
  });
});

describe("diff binary (should succeed as diff)", () => {
  it("diff -u old.txt new.txt → diff", async () => {
    const r = await parseShellSemantic("diff -u old.txt new.txt");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([diff()]);
  });

  it("diff file1 file2 → diff", async () => {
    const r = await parseShellSemantic("diff file1 file2");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([diff()]);
  });
});

describe("git show object reads", () => {
  it.each([
    ["HEAD:src/main.ts", "src/main.ts"],
    ["refs/heads/topic:src/main.ts", "src/main.ts"],
    ["abc123:README.md", "README.md"],
    ["HEAD~2^1~3:f.d", "f.d"],
    ["HEAD^2:x.py", "x.py"],
    ["refs/heads/topic\u0085branch:f.d", "f.d"],
    [":f.d", "f.d"],
    ["HEAD:file:with space.d", "file:with space.d"],
    ["v1.2-3-gabc123:f.d", "f.d"],
    ["HEAD:", ""],
    ["HEAD:-b.d", "-b.d"],
  ])("reads %s as Git object rows for %j", async (operand, filePath) => {
    const result = await parseShellSemantic(`git show '${operand}'`);
    assert(result.ok);
    expect(segmentsOf(result.value)).toEqual([gitRows(filePath)]);
  });

  it.each([
    "git show ':/unit3-unique'",
    "git show ':/unit3-unique' && cat fixture",
    "git show HEAD..HEAD:f.d",
    "git show HEAD..HEAD:f.d && cat b.d",
    "git show :0:Makefile",
    "git show :0:Makefile && cat Makefile",
    "git show HEAD...HEAD:f.d",
    "git show 'HEAD^{tree}:f.d'",
    "git show 'HEAD^{/unit3-unique}:f.d'",
    "git show 'HEAD@{1}:f.d'",
    "git show 'main@{upstream}:f.d'",
    "git show '^HEAD:f.d'",
    "git show 'HEAD~:f.d'",
    "git show 'HEAD^:f.d'",
    "git show 'HEAD^parent:f.d'",
    "git show main:",
    "git show HEAD:/f.d",
    "git show HEAD:sub/../f.d",
    "git show HEAD:./f.d",
    "git show HEAD:sub//f.d",
    "git show HEAD:sub/./f.d",
    "git show 'HEAD:sub^!'",
    "git show 'HEAD:sub^@'",
    "git show 'HEAD:sub^-1'",
    "git show 'HEAD:*.d'",
    "git show 'HEAD:f?.d'",
    "git show 'HEAD:f[.d'",
    "git show ':!f.d'",
    "git show ':(literal)f.d'",
    "git show HEAD:f.d..HEAD",
    "git show HEAD:f.d...HEAD",
    "git show HEAD:f.d..",
  ])("rejects unsupported object specification in %s", async (command) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "unsupported_command",
      reason: "unsupported git show object specification",
    });
  });
});

describe("git show with multiple operands including an object path", () => {
  it.each([
    "git show HEAD:README.md HEAD:src/main.ts",
    "git show HEAD~1 HEAD:README.md",
    "git show HEAD:README.md HEAD~1",
  ])("%s → reject (multiple_paths)", async (command) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "multiple_paths",
      reason: "git show object reads require exactly one object operand",
    });
  });
});

describe("git show object syntax with options or operand separators", () => {
  it.each([
    "git show -- HEAD:tracked.d && cat b.d",
    "git show --end-of-options HEAD:a.d -dash:b.py && cat b.d",
    "git show --end-of-options -dash:b.py HEAD:a.d && cat b.d",
    "git show -- HEAD:tracked.d",
    "git show --end-of-options HEAD:a.d -dash:b.py",
    "git show --end-of-options -dash:b.py HEAD:a.d",
    "git show -- -dash:tracked.d",
    "git show --end-of-options -dash:b.py",
    "git show --no-color HEAD:a.d",
    "git show HEAD:a.d --no-color",
    "git --no-pager show HEAD:a.d",
  ])("%s → reject (unsupported_option)", async (command) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "unsupported_option",
      reason:
        "git show object reads do not support options or operand separators",
    });
  });
});

describe("git diff pipelines (should succeed as diff)", () => {
  it("git diff | head -100 → diff (pipeline with formatting)", async () => {
    const r = await parseShellSemantic("git diff | head -100");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([diff()]);
  });

  it("git diff | sed -n '1,260p' → diff (pipeline with formatting)", async () => {
    const r = await parseShellSemantic("git diff | sed -n '1,260p'");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([diff()]);
  });

  it("git diff | sort | uniq → diff (opaque transforms over diff at any depth)", async () => {
    const r = await parseShellSemantic("git diff | sort | uniq");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([diff()]);
  });

  it("git diff | head -n 5 | sort → diff (mixed transforms over diff)", async () => {
    const r = await parseShellSemantic("git diff | head -n 5 | sort");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([diff()]);
  });
});

describe("unsupported git commands (should reject)", () => {
  it("git push origin main → reject", async () => {
    const r = await parseShellSemantic("git push origin main");
    expect(r.ok).toBe(false);
  });

  it("git commit -m 'msg' → reject", async () => {
    const r = await parseShellSemantic("git commit -m 'msg'");
    expect(r.ok).toBe(false);
  });

  it("git log (without -p) → reject", async () => {
    const r = await parseShellSemantic("git log");
    expect(r.ok).toBe(false);
  });
});

describe("shell wrapper with git/diff commands", () => {
  it("sh -c 'git diff' → diff", async () => {
    const r = await parseShellSemantic("sh -c 'git diff'");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([diff()]);
  });

  it("bash -lc 'git show HEAD:file.ts' → read", async () => {
    const r = await parseShellSemantic("bash -lc 'git show HEAD:file.ts'");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([gitRows("file.ts")]);
  });
});

describe("unclassified interpreter scripts", () => {
  it.each([
    "python - <<'PY'\nimport json\nprint(\"hi\")\nPY",
    "python3 - <<'PYTHON'\nprint(\"hello\")\nPYTHON",
    "node - <<'JS'\nconsole.log(42)\nJS",
    "ruby - <<'RUBY'\nputs \"hello\"\nRUBY",
    'ruby - <<RUBY\nputs "hello"\nRUBY',
    "python3 - <<'PY'\nprint(42)\nPY",
    "unknown_interpreter - <<'EOF'\ncode\nEOF",
  ])("rejects a heredoc without a file write: %j", async (command) => {
    await expect(parseShellSemantic(command)).resolves.toEqual(
      unsupportedHeredoc,
    );
  });

  it.each([
    "python3 -c 'import sys; print(sys.version)'",
    "node -e 'console.log(42)'",
    "perl -e 'print \"hello\\n\"'",
    "python script.py",
  ])("rejects an unsupported interpreter command: %s", async (command) => {
    await expect(parseShellSemantic(command)).resolves.toEqual(
      unsupportedScript(),
    );
  });
});

describe("source tree parsing and invariants", () => {
  it("does not classify wrappers with bare atomic-close suffix arguments", async () => {
    for (const source of ["cat >&- x", "cat <&- x", "bash -c 'echo x' >&- x"]) {
      const result = await parseShellSemantic(source);
      expect(result.ok, source).toBe(false);
    }
  });

  it("keeps adjacent fd-zero redirects on the typed raw semantic path", async () => {
    for (const source of [
      "cat >a 0>/tmp/output.py <<EOF\nprint(1)\nEOF",
      "cat >a 0>&1",
      "cat >a 0<&1",
      "cat >a 01>/tmp/output.py",
      "bash -c 'cat >a 0>/tmp/output.py'",
      "cat >a 0>/tmp/output.py 1>&2",
    ]) {
      const result = await parseShellSemantic(source);
      expect(result.ok, source).toBe(false);
    }
  });

  it("rejects adjacent numeric descriptors across line continuations", async () => {
    for (const source of [
      "cat 0\\\n>out",
      "cat 0\\\r\n>out",
      "cat 01\\\n>out",
      "cat 01\\\r\n>out",
      "cat >a 0\\\n>/tmp/output.py <<EOF\nprint(1)\nEOF",
      "cat >a 0\\\r\n>/tmp/output.py <<EOF\r\nprint(1)\r\nEOF",
      "cat <<EOF 0\\\n>/tmp/output.py\nprint(1)\nEOF",
      "cat <<EOF 0\\\r\n>/tmp/output.py\r\nprint(1)\r\nEOF",
    ]) {
      const result = await parseShellSemantic(source);
      expect(result, source).toMatchObject({
        ok: false,
        code: "unsafe_shell_syntax",
      });
    }
  });

  it("keeps a whitespace boundary before a continuation numeric argument", async () => {
    for (const source of ["cat >a 0 \\\n>out", "cat >a 0 \\\r\n>out"]) {
      const result = await parseShellSemantic(source);
      expect(result, source).not.toMatchObject({
        ok: false,
        code: "unsafe_shell_syntax",
      });
    }
  });

  it("maps continued variable descriptors to unsafe shell syntax", async () => {
    for (const source of ["cat {fd}\\\n>out", "cat {fd}\\\r\n>out"]) {
      await expect(parseShellSemantic(source)).resolves.toMatchObject({
        ok: false,
        code: "unsafe_shell_syntax",
      });
    }
  });

  it("does not classify words from later prefix channels as a wrapper", async () => {
    for (const source of [
      "{fd}\\\n>one echo >two bash -c 'echo hi'",
      "{fd}\\\r\n>one echo >two bash -c 'echo hi'",
      "{fd}\\\n>&- echo hi",
      "{fd}\\\r\n>&- echo hi",
      "{fd}\\\n<&- echo hi",
      "{fd}\\\r\n<&- echo hi",
    ]) {
      const result = await parseShellSemantic(source);
      expect(result, source).not.toMatchObject({
        ok: true,
        value: { kind: "output", output: [{ kind: "rows" }] },
      });
    }
    for (const source of [
      "{a}\\\n>one {b} \\\n>two cat >/tmp/output.py <<EOF\nprint(1)\nEOF",
      "{a}\\\r\n>one {b} \\\r\n>two cat >/tmp/output.py <<EOF\r\nprint(1)\r\nEOF",
    ]) {
      expect(await parseShellSemantic(source), source).not.toMatchObject({
        ok: true,
        value: { kind: "output", output: [{ kind: "rows" }] },
      });
    }
  });

  it("rejects unaccounted anonymous recovered-prefix children", async () => {
    for (const source of [
      "{fd}\\\n>one bash -c 'echo hi' )",
      "{fd}\\\r\n>one bash -c 'echo hi' )",
      "{fd}\\\n>one echo >two )",
      "{fd}\\\r\n>one echo >two )",
      "{fd}\\\n>one echo >two $(",
      "{fd}\\\r\n>one echo >two $(",
    ]) {
      await expect(parseShellSemantic(source)).resolves.toMatchObject({
        ok: false,
        code: "unsafe_shell_syntax",
      });
    }
  });

  it("rejects malformed atomic-close error fragments", async () => {
    const descriptors = ["", "2", "{fd}"] as const;
    const operators = [">&-", "<&-"] as const;
    const fragments = ['""(', '"" )', '""`'] as const;
    for (const descriptor of descriptors) {
      for (const operator of operators) {
        for (const fragment of fragments) {
          const source = `cat ${descriptor}${operator}${fragment} extra`;
          await expect(parseShellSemantic(source)).resolves.toMatchObject({
            ok: false,
            code: "unsafe_shell_syntax",
          });
        }
      }
    }
    for (const source of [
      'cat >/tmp/output.py 2>&-""( extra <<EOF\nprint(1)\nEOF',
      'cat >/tmp/output.py 2>&-""( extra <<EOF\r\nprint(1)\r\nEOF',
    ]) {
      await expect(parseShellSemantic(source)).resolves.toMatchObject({
        ok: false,
        code: "unsafe_shell_syntax",
      });
    }
  });

  it("rejects orphaned nonempty atomic-close continuation fragments", async () => {
    const descriptors = ["", "2", "{fd}"] as const;
    const operators = [">&-", "<&-"] as const;
    const lineEndings = ["\n", "\r\n"] as const;
    const fragments = ["x", '"x"', "$(printf x)"] as const;

    for (const descriptor of descriptors) {
      for (const operator of operators) {
        for (const lineEnding of lineEndings) {
          for (const fragment of fragments) {
            for (const source of [
              `: ${descriptor}${operator}\\${lineEnding}${fragment}`,
              `bash -c 'echo hi' ${descriptor}${operator}\\${lineEnding}${fragment}`,
              `cat >/tmp/output.py ${descriptor}${operator}\\${lineEnding}${fragment} <<EOF${lineEnding}print(1)${lineEnding}EOF`,
            ]) {
              await expect(parseShellSemantic(source)).resolves.toMatchObject({
                ok: false,
                code: "unsafe_shell_syntax",
              });
            }
          }
        }
      }
    }
  });

  it("rejects malformed atomic-close errors after continued empty fragments", async () => {
    const descriptors = ["", "2", "{fd}"] as const;
    const operators = [">&-", "<&-"] as const;
    const lineEndings = ["\n", "\r\n"] as const;
    const fragments = ['""(', '"" )', '""`'] as const;

    for (const descriptor of descriptors) {
      for (const operator of operators) {
        for (const lineEnding of lineEndings) {
          for (const fragment of fragments) {
            for (const source of [
              `: ${descriptor}${operator}\\${lineEnding}${fragment} extra`,
              `bash -c 'echo hi' ${descriptor}${operator}\\${lineEnding}${fragment} extra`,
              `cat >/tmp/output.py ${descriptor}${operator}\\${lineEnding}${fragment} extra <<EOF${lineEnding}print(1)${lineEnding}EOF`,
            ]) {
              await expect(parseShellSemantic(source)).resolves.toMatchObject({
                ok: false,
                code: "unsafe_shell_syntax",
              });
            }
          }
        }
      }
    }
  });

  it("maps continued atomic closes to unsafe shell syntax", async () => {
    await expect(parseShellSemantic(': >&-\\\n\\"\\"')).resolves.toMatchObject({
      ok: false,
      code: "unsafe_shell_syntax",
    });
  });

  it("maps ambiguous redirect ownership to a typed semantic rejection", async () => {
    const parsed = await loadParsedShellDocument("cat >{fd}>b");
    expect(parsed).toMatchObject({
      ok: false,
      reason: "unsafe_shell_syntax",
      issue: "error_node",
    });
    const semantic = await parseShellSemantic("cat >{fd}>b");
    expect(semantic).toEqual({
      ok: false,
      code: "unsafe_shell_syntax",
      reason: "shell parser rejected syntax: error_node",
    });
  });

  it("quoted wrapper command parses to a root shell node with payload embed", async () => {
    const cmd =
      "/run/current-system/sw/bin/zsh -lc 'program --some-flag -y \"hello world\"'";
    const parsed = await buildLoadedShellSourceTree(cmd);
    expect(parsed.language).toBe("bash");
    expect(parsed.text).toBe(cmd);
    const payload = parsed.segments.find((s) => s.kind === "embed");
    expect(payload?.kind).toBe("embed");
    if (!payload) return;
    expect(parsed.text.slice(payload.span.start, payload.span.end)).toBe(
      'program --some-flag -y "hello world"',
    );
    expect(payload.content.language).toBe("bash");
    expect(payload.content.text).toBe('program --some-flag -y "hello world"');
  });

  it("double-quoted wrapper command keeps raw escaped source span", async () => {
    const cmd =
      '/run/current-system/sw/bin/zsh -lc "nl -ba source/cydo/app.d | sed -n \'720,790p\' && rg -n \\"CYDO_SKIP_LOAD_TASKS\\" -n source tests"';
    const parsed = await buildLoadedShellSourceTree(cmd);
    expect(parsed.text).toBe(cmd);
    const payload = parsed.segments.find((s) => s.kind === "embed");
    expect(payload?.kind).toBe("embed");
    if (!payload) return;

    expect(parsed.text.slice(payload.span.start, payload.span.end)).toBe(
      "nl -ba source/cydo/app.d | sed -n '720,790p' && rg -n \\\"CYDO_SKIP_LOAD_TASKS\\\" -n source tests",
    );
    expect(payload.content.text).toBe(
      "nl -ba source/cydo/app.d | sed -n '720,790p' && rg -n \"CYDO_SKIP_LOAD_TASKS\" -n source tests",
    );
  });

  it("wrapper payload command remains semantic unsupported_command", async () => {
    const cmd =
      "/run/current-system/sw/bin/zsh -lc 'program --some-flag -y \"hello world\"'";
    const r = await parseShellSemantic(cmd);
    expect(r.ok).toBe(false);
    if (r.ok) return;
    expect(r.code).toBe("unsupported_command");
  });

  it("wrapped python heredoc creates nested wrapper + heredoc embeds", async () => {
    const cmd =
      "/run/current-system/sw/bin/zsh -lc \"python - <<'PY'\nprint('x')\nPY\"";
    const parsed = await buildLoadedShellSourceTree(cmd);
    const wrapper = parsed.segments.find((s) => s.kind === "embed");
    expect(wrapper?.kind).toBe("embed");
    if (!wrapper) return;
    const heredoc = wrapper.content.segments.find((s) => s.kind === "embed");
    expect(heredoc?.kind).toBe("embed");
    if (!heredoc) return;
    expect(heredoc.origin).toEqual({
      language: "bash",
      construct: "heredoc-body",
      attributes: {
        delimiter: "PY",
        quoted: true,
        supportsExitReentry: false,
      },
    });
    expect(heredoc.presentation).toEqual({ kind: "rich" });
    expect(heredoc.content.language).toBe("python");
    expect(heredoc.content.text).toBe("print('x')");
    expect(parsed.text).toBe(cmd);
  });

  it("segment spans are offsets into each containing node text", async () => {
    const cmd = "cat > /tmp/a/output.md <<'EOF'\n# Title\nEOF";
    const parsed = await buildLoadedShellSourceTree(cmd);
    for (const segment of parsed.segments) {
      const parentSlice = parsed.text.slice(
        segment.span.start,
        segment.span.end,
      );
      expect(parentSlice.length).toBe(segment.span.end - segment.span.start);
      if (segment.kind === "embed") {
        expect(segment.content.text).toBe("# Title");
      }
    }
  });

  it("dynamic double-quoted wrapper payload stays plain shell text", async () => {
    const parsed = await loadParsedShellDocument(
      '/run/current-system/sw/bin/zsh -lc "cat $HOME/README.md"',
    );
    expect(parsed.ok).toBe(true);
    if (!parsed.ok) return;
    const tree = buildFlowSourceTree(
      analyzeShellDocument(parsed.document, toolOutput),
    );
    expect(tree.segments).toEqual([
      { kind: "text", span: { start: 0, end: tree.text.length } },
    ]);
    expect(tree.text).toBe(parsed.document.source);
  });

  it.each([
    ["indented", "cat <<-EOF\n\tx\n\tEOF", { start: 4, end: 7 }],
    ["incomplete", "cat <<'EOF'\nhello", { start: 4, end: 17 }],
  ])("rejects a standalone %s heredoc", async (issue, source, span) => {
    await expect(loadParsedShellDocument(source)).resolves.toEqual({
      ok: false,
      reason: "invalid_heredoc",
      issue,
      span,
      ...(issue === "incomplete" ? { completePrefix: null } : {}),
    });
  });

  it("quoted << literal remains parseable and keeps search semantic behavior", async () => {
    const cmd = "rg -n '<<' web/src/lib/sourceTree.ts";
    const parsed = await buildLoadedShellSourceTree(cmd);
    expect(parsed.text).toBe(cmd);
    const semantic = await parseShellSemantic(cmd);
    expect(semantic.ok).toBe(true);
    assert(semantic.ok);
    expect(segmentsOf(semantic.value)).toEqual([
      fileRows("web/src/lib/sourceTree.ts", all, grep),
    ]);
  });
});

describe("heredoc writer literal content", () => {
  const firstWrite = "cat >a <<A\nx\nA";

  it("rejects command substitution in a redirect overridden by the heredoc", async () => {
    const command = `${firstWrite}\ncat <"$(echo x)" >b <<B\ny\nB`;
    await expect(parseShellSemantic(command)).resolves.toMatchObject({
      ok: false,
      code: "unsupported_command",
      reason: "command substitution in a heredoc writer",
    });
  });

  it("rejects command substitution in an unquoted body of a later write", async () => {
    const command = `${firstWrite}\ncat >b <<B\n$(echo x)\nB`;
    await expect(parseShellSemantic(command)).resolves.toMatchObject({
      ok: false,
      code: "unsupported_command",
      reason: "unquoted heredoc body is not literal",
    });
  });

  it.each(["$X", "`echo x`", "a\\b"])(
    "rejects an unquoted heredoc body containing %j",
    async (body) => {
      await expect(
        parseShellSemantic(`cat >b <<B\n${body}\nB`),
      ).resolves.toMatchObject({
        ok: false,
        code: "unsupported_command",
        reason: "unquoted heredoc body is not literal",
      });
    },
  );

  it.each(["'B'", '"B"'])(
    "accepts the same substitution syntax as literal text with delimiter %s",
    async (delimiter) => {
      const command = `${firstWrite}\ncat >b <<${delimiter}\n$(echo x)\nB`;
      await expect(parseShellSemantic(command)).resolves.toMatchObject({
        ok: true,
        value: { kind: "write" },
      });
    },
  );

  it.each([
    ["a plain unquoted body", "cat >b <<B\nplain\nB"],
    ["an overridden parameter-only redirect", `cat <"$X" >b <<'B'\ny\nB`],
  ])("accepts %s as a write", async (_label, command) => {
    await expect(parseShellSemantic(command)).resolves.toMatchObject({
      ok: true,
      value: { kind: "write" },
    });
  });

  it("preserves the rejection reason for a substituted output path", async () => {
    const command = `cat > "$(mktemp)" <<'B'\ny\nB`;
    await expect(parseShellSemantic(command)).resolves.toMatchObject({
      ok: false,
      code: "unsupported_command",
      reason: "unsupported heredoc command",
    });
  });
});

describe("sequential heredoc writes", () => {
  const first = "cat > a.md <<'A'\n# a\nA";
  const second = "cat > b.py <<'B'\nprint(1)\nB";
  const writes = `${first}\n${second}`;
  const script = "python3 - <<'PY'\nprint(1)\nPY";
  const echoingWriter = "tee a.md <<'A'\n# a\nA";
  const readback = (path: string) => `ls -l ${path} && sed -n '1,2p' ${path}`;

  it.each([
    ["two writes", writes],
    ["leading cd in an && list", `cd d && ${writes}`],
    ["setup between writers", `${first}\nX=1; mkdir -p d && ${second}`],
    ["a terminal colon", `${writes}\n:;`],
    ["an unrelated trailing command", `${writes}\nls -1 src`],
    [
      "exact readback with an echoing tee",
      `${echoingWriter}\n${second}\n${readback("b.py")}`,
    ],
    [
      "exact readback with an echoing final tee",
      `${second}\n${echoingWriter}\n${readback("b.py")}`,
    ],
    ["readback of a different file", `${writes}\n${readback("other.md")}`],
  ])(
    "classifies %s as a write without an output plan",
    async (_label, command) => {
      await expect(parseShellSemantic(command)).resolves.toEqual({
        ok: true,
        value: { kind: "write", command, output: undefined },
      });
    },
  );

  it.each([
    [writes, "a.md", "a.md"],
    [writes, "b.py", "b.py"],
    [`cd d && ${first}\ncd sub && ${second}`, "b.py", "d/sub/b.py"],
  ])("plans trailing readback of %s at %s", async (writes, operand, path) => {
    const command = `${writes}\n${readback(operand)}`;
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: true,
      value: {
        kind: "write",
        command,
        output: [
          summaryLine(),
          fileRows(path, { type: "lines", start: 1, end: 2 }),
        ],
      },
    });
  });

  it.each([
    ["a script before a write", `${script}\n${first}`, unsupportedHeredoc],
    ["a script after a write", `${first}\n${script}`, unsupportedHeredoc],
    [
      "a Bash special variable between writers",
      `${first}\nCDPATH=/\ncd tmp\n${second}\nls -l b && sed -n '1,2p' b`,
      {
        ok: false,
        code: "invalid_heredoc",
        reason:
          "only leading setup commands are supported before a heredoc write",
      },
    ],
    [
      "a dynamic assignment between writers",
      `${first}\nX=$(pwd)\n${second}`,
      {
        ok: false,
        code: "invalid_heredoc",
        reason:
          "only leading setup commands are supported before a heredoc write",
      },
    ],
    [
      "a non-setup command between writers",
      `${first}\necho extra\n${second}`,
      {
        ok: false,
        code: "invalid_heredoc",
        reason:
          "only leading setup commands are supported before a heredoc write",
      },
    ],
    [
      "split second same-line opener",
      "python3 - <<A <<B\nfirst\nA\nsecond\nB\n",
      {
        ok: false,
        code: "invalid_heredoc",
        reason: "shell parser rejected heredoc: same_line",
      },
    ],
    [
      "stranded first same-line opener",
      "cat <<A > f1; cat <<B > f2\nfirst\nA\nsecond\nB\n",
      {
        ok: false,
        code: "invalid_heredoc",
        reason: "shell parser rejected heredoc: same_line",
      },
    ],
    [
      "stranded opener across an escaped LF",
      "cat <<A > f1; \\\ncat <<B > f2\nx\nA\ny\nB",
      {
        ok: false,
        code: "invalid_heredoc",
        reason: "shell parser rejected heredoc: same_line",
      },
    ],
  ])("rejects %s", async (_label, command, expected) => {
    await expect(parseShellSemantic(command)).resolves.toEqual(expected);
  });
});

describe("whole-command shell wrapper semantic unwrapping", () => {
  it.each([
    "zsh -lc 'cat README.md'",
    "env FOO=1 zsh -lc 'cat README.md'",
    "zsh -lc 'cat README.md' 2>/dev/null",
  ])("unwraps %s", async (command) => {
    const result = await parseShellSemantic(command);
    expect(result.ok).toBe(true);
    assert(result.ok);
    expect(segmentsOf(result.value)).toEqual([fileRows("README.md")]);
  });

  it.each([
    "cd /tmp && zsh -lc 'cat README.md'",
    "echo before && zsh -lc 'cat README.md'",
    "zsh -lc 'cat README.md' && echo after",
    "echo before | zsh -lc 'cat README.md'",
    "zsh -lc 'cat README.md' | cat",
    "zsh -lc 'cat README.md'; echo after",
    "zsh -lc 'cat README.md'\necho after",
    ">prefix zsh -lc 'cat README.md'",
  ])("does not unwrap compound source %s", async (command) => {
    const result = await parseShellSemantic(command);
    expect(result.ok).toBe(false);
    if (!result.ok && !command.startsWith(">prefix"))
      expect(result.code).toBe("unsupported_command");
  });

  it("keeps recursive direct wrappers in the existing unsupported semantic path", async () => {
    const result = await parseShellSemantic(
      "zsh -lc \"bash -lc 'cat README.md'\"",
    );
    expect(result).toEqual({
      ok: false,
      code: "unsupported_command",
      reason:
        "only cat, nl, sed, head, tail, git, diff, and interpreters are recognized",
    });
  });
});

describe("batch 1 wrapper quoting and heredoc source preservation", () => {
  it("zsh -cl wrapper is supported", async () => {
    const r = await parseShellSemantic("zsh -cl 'cat README.md'");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([fileRows("README.md")]);
  });

  it("single-quoted wrapper payload supports close/escape/reopen syntax", async () => {
    const r = await parseShellSemantic("zsh -lc 'cat '\\''README.md'\\'''");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([fileRows("README.md")]);
  });

  it("adjacent wrapper payload fragments are parsed as one argv word", async () => {
    const r = await parseShellSemantic("zsh -lc 'cat README.md''x'");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([fileRows("README.mdx")]);
  });

  it("wrapper payload split by whitespace is rejected as extra argv", async () => {
    const r = await parseShellSemantic("zsh -lc 'cat README.md' 'x'");
    expect(r.ok).toBe(false);
  });

  it.each(["$HOME", "$(pwd)", "${x}", "`pwd`"])(
    "rejects dynamic outer wrapper payload %s",
    async (expansion) => {
      const command = `/run/current-system/sw/bin/zsh -lc "cat > ${expansion}/f.md <<'EOF'\n# Title\nEOF"`;
      await expect(parseShellSemantic(command)).resolves.toEqual({
        ok: false,
        code: "unsupported_command",
        reason: "nonliteral command",
      });
    },
  );

  it.each([
    ["tee 21420/doc.md >/dev/null", " && "],
    ["cat >21420/doc.md", " && "],
    ["tee 21420/doc.md >/dev/null", "\n"],
    ["cat >21420/doc.md", "\n"],
  ])(
    "classifies and preserves wrapped Markdown for %s with joiner %j",
    async (writer, joiner) => {
      const body = "# Title\n\nSome *markdown* with a list:\n- a\n- b";
      const command = `/run/current-system/sw/bin/zsh -lc "mkdir -p 21420${joiner}${writer} <<'EOF'\n${body}\nEOF"`;
      const tree = await buildLoadedShellSourceTree(command);
      const wrapper = tree.segments.find((segment) => segment.kind === "embed");
      assert(wrapper);
      const heredoc = wrapper.content.segments.find(
        (segment) => segment.kind === "embed",
      );
      expect(heredoc).toMatchObject({
        origin: { construct: "heredoc-body" },
        content: { language: "markdown", text: body },
        presentation: { kind: "rich" },
      });
      await expect(parseShellSemantic(command)).resolves.toEqual({
        ok: true,
        value: { kind: "write", command, output: undefined },
      });
    },
  );

  it("rejects semantic classification of a zsh-wrapped Python heredoc", async () => {
    const command =
      "/run/current-system/sw/bin/zsh -lc \"python - <<'PY'\nprint('x')\nPY\"";
    await expect(parseShellSemantic(command)).resolves.toEqual(
      unsupportedHeredoc,
    );
  });

  it("wrapped markdown heredoc with trailing ls -l && sed gets output plan", async () => {
    const cmd =
      "/run/current-system/sw/bin/zsh -lc \"mkdir -p /tmp/a\ncat > /tmp/a/output.md <<'EOF'\n# Title\nEOF\nls -l /tmp/a/output.md && sed -n '1,80p' /tmp/a/output.md\"";
    const r = await parseShellSemantic(cmd);
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(r.value.kind).toBe("write");
    expect(plan(r.value)?.blocks.map((b: { id: string }) => b.id)).toEqual([
      "0",
      "1",
    ]);
    expect(plan(r.value)?.blocks[1]?.location).toEqual({
      kind: "from-cursor",
      end: { kind: "end-of-output", requiresComplete: true },
      validator: "non-empty",
    });
  });

  it("wrapped markdown heredoc with ls -1 dir has no markdown output plan", async () => {
    const cmd =
      "/run/current-system/sw/bin/zsh -lc \"mkdir -p /tmp/a\ncat > /tmp/a/output.md <<'EOF'\n# Title\nEOF\nls -1 /tmp/a\"";
    const r = await parseShellSemantic(cmd);
    expect(r.ok).toBe(true);
    if (!r.ok) return;
    expect(r.value.kind).toBe("write");
    expect(plan(r.value)).toBeUndefined();
  });

  it("escaped wrapper payload keeps heredoc body projection aligned", async () => {
    const cmd =
      "/run/current-system/sw/bin/zsh -lc \"cat > /tmp/a\\\\b.md <<'EOF'\n# T\nEOF\"";
    const r = await parseShellSemantic(cmd);
    expect(r.ok).toBe(true);
    if (!r.ok) return;
    expect(r.value.kind).toBe("write");
  });

  it("mixed-quoted wrapper heredoc emits wrapper segments and clean embedded content", async () => {
    const cmd =
      "/run/current-system/sw/bin/zsh -lc \"cat > /tmp/cydo-heredoc-render.md <<'EOF'\nheredoc body with \\\"quotes\\\" and \"'$literal\nEOF'";
    const r = await parseShellSemantic(cmd);
    expect(r.ok).toBe(true);
    if (!r.ok) return;
    expect(r.value.kind).toBe("write");
  });

  it("heredoc body containing << does not trigger false multi-heredoc rejection", async () => {
    const cmd =
      "/run/current-system/sw/bin/zsh -lc \"mkdir -p /tmp/a\ncat > /tmp/a/output.md <<'EOF'\nline with << inside body\nEOF\nls -1 /tmp/a\"";
    const r = await parseShellSemantic(cmd);
    expect(r.ok).toBe(true);
    if (!r.ok) return;
    expect(r.value.kind).toBe("write");
  });

  it("trailing quoted << literal after heredoc does not trigger false multi-heredoc rejection", async () => {
    const cmd = "cat > /tmp/a/output.md <<'EOF'\n# Title\nEOF\necho '<<'";
    const parsed = await buildLoadedShellSourceTree(cmd);
    expect(parsed.text).toBe(cmd);
    const r = await parseShellSemantic(cmd);
    expect(r.ok).toBe(true);
    if (!r.ok) return;
    expect(r.value.kind).toBe("write");
  });

  it("trailing comment with << after heredoc does not trigger false multi-heredoc rejection", async () => {
    const cmd = "cat > /tmp/a/output.md <<'EOF'\n# Title\nEOF\n# << comment";
    const parsed = await buildLoadedShellSourceTree(cmd);
    expect(parsed.text).toBe(cmd);
    const r = await parseShellSemantic(cmd);
    expect(r.ok).toBe(true);
    if (!r.ok) return;
    expect(r.value.kind).toBe("write");
  });

  it("trailing ;# comment with << after heredoc does not trigger false multi-heredoc rejection", async () => {
    const cmd = "cat > /tmp/a/output.md <<'EOF'\n# Title\nEOF\n:;# << comment";
    const parsed = await buildLoadedShellSourceTree(cmd);
    expect(parsed.text).toBe(cmd);
    const r = await parseShellSemantic(cmd);
    expect(r.ok).toBe(true);
    if (!r.ok) return;
    expect(r.value.kind).toBe("write");
  });

  it("treats the normalized bare :; suffix like the comment-equivalent write", async () => {
    const cmd = "cat > /tmp/a/output.md <<'EOF'\n# Title\nEOF\n:;";
    const r = await parseShellSemantic(cmd);
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(r.value).toEqual({
      kind: "write",
      command: cmd,
      output: undefined,
    });
  });

  it("trailing here-string <<< after heredoc is not treated as second heredoc", async () => {
    const cmd =
      "cat > /tmp/a/output.md <<'EOF'\n# Title\nEOF\ngrep foo <<< 'bar'";
    const parsed = await buildLoadedShellSourceTree(cmd);
    expect(parsed.text).toBe(cmd);
    const r = await parseShellSemantic(cmd);
    expect(r.ok).toBe(true);
    if (!r.ok) return;
    expect(r.value.kind).toBe("write");
  });

  it("unwrapped heredoc embedded-content source span points to body text", async () => {
    const cmd = "cat > /tmp/a/output.md <<'EOF'\n# Title\nEOF";
    const r = await parseShellSemantic(cmd);
    expect(r.ok).toBe(true);
    if (!r.ok) return;
    expect(r.value.kind).toBe("write");
  });
});

describe("search without -n", () => {
  it.each([
    "rg x f.d",
    "rg -C1 x f.d",
    "rg x f.d | head -3",
    "cat a.d && rg x b.d | cat",
  ])("%s rejects file search without line numbers", async (command) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "unsupported_option",
      reason:
        "rg without -n/--line-number is not planned: its output depends on whether the operand is a directory",
    });
  });

  it.each([
    "cat f.d | rg x",
    "nl f.d | rg x",
    "grep -n p f.d | rg x",
    "git diff | rg x",
  ])("%s rejects stdin search without line numbers", async (command) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "unsupported_option",
      reason: "rg without -n/--line-number is not planned",
    });
  });

  it("rejects grep context without line numbers", async () => {
    await expect(parseShellSemantic("grep -A2 x f.d")).resolves.toEqual({
      ok: false,
      code: "unsupported_option",
      reason: "grep context lines require -n/--line-number",
    });
  });

  it.each([
    ["nl f.d | grep x", "nl-numbered"],
    ["grep -n p f.d | grep x", "search"],
    ["git diff | grep x", "diff"],
  ])("%s rejects searching this output", async (command, kind) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "unsafe_shell_syntax",
      reason: `search over ${kind} output is not supported`,
    });
  });

  it.each([
    ["grep x a.d b.d", "multiple_paths", "unexpected grep operand b.d"],
    ["rg x a.d b.d", "multiple_paths", "unexpected rg operand b.d"],
    ["cat f.d | rg x a.d", "multiple_paths", "unexpected rg operand a.d"],
    ['grep "" f.d', "variable_path", "grep pattern must be non-empty"],
    ['rg "" f.d', "variable_path", "rg pattern must be non-empty"],
    ['rg x ""', "variable_path", "rg file operand must name a file"],
    ["grep -i x f.d", "unsupported_option", "unsupported grep option -i"],
  ])("%s still rejects invalid arguments", async (command, code, reason) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code,
      reason,
    });
  });

  it("plans a standalone unnumbered grep member alongside file rows", async () => {
    const result = await parseShellSemantic("cat a.d && grep x b.d");
    assert(result.ok);
    expect(plan(result.value)?.blocks).toEqual([
      {
        id: "0",
        format: { kind: "content", language: "d" },
        location: {
          kind: "from-cursor",
          end: { kind: "end-of-output", requiresComplete: true },
          validator: "non-empty",
        },
      },
    ]);
  });
});

describe("search lists", () => {
  it("rejects an unnumbered standalone rg list member", async () => {
    await expect(parseShellSemantic("cat a.d && rg x b.d")).resolves.toEqual({
      ok: false,
      code: "unsupported_option",
      reason:
        "rg without -n/--line-number is not planned: its output depends on whether the operand is a directory",
    });
  });

  it.each([
    ["grep -n x a.d && grep -n y b.d", "colon-line-number-prefixed"],
    ["grep -n x a.d && grep -n -A1 y b.d", "line-number-prefixed-with-context"],
    ["rg -n -A1 x a.d && rg -n y b.d", "line-number-prefixed-with-context"],
  ])("%s plans one D search block", async (command, validator) => {
    const result = await parseShellSemantic(command);
    assert(result.ok);
    expect(plan(result.value)?.blocks).toEqual([
      {
        id: "0",
        format: {
          kind: "individual-lines",
          format: {
            kind: "line-number-prefixed",
            format: { kind: "content", language: "d" },
          },
        },
        location: {
          kind: "from-cursor",
          end: { kind: "end-of-output", requiresComplete: true },
          validator,
        },
      },
    ]);
  });

  it.each(["grep -n x a.d && echo done", "cat a.d | grep -n x && echo done"])(
    "%s preserves the search and trailing literal",
    async (command) => {
      const result = await parseShellSemantic(command);
      assert(result.ok);
      expect(segmentsOf(result.value)).toEqual([
        fileRows("a.d", all, grep),
        literal("done\n"),
      ]);
      expect(plan(result.value)?.blocks.map((block) => block.location)).toEqual(
        [
          {
            kind: "from-cursor",
            end: { kind: "before-block", blockId: "1" },
            validator: "colon-line-number-prefixed",
          },
          { kind: "unique-literal", text: "done\n", include: "self" },
        ],
      );
    },
  );

  it.each([
    [
      "grep -n x a.d && grep -n y b.py",
      "concatenated rows have different languages: d, python",
    ],
    [
      "grep -n x a.d && cat b.d",
      "search rows cannot be concatenated with file rows",
    ],
    [
      "echo a && echo b",
      "list must contain at least one file-content or search command",
    ],
  ])("rejects %s", async (command, reason) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "unsupported_command",
      reason,
    });
  });
});

describe("grep output boundaries", () => {
  it.each([
    ["-r", "-r"],
    ["-R", "-R"],
    ["--recursive", "--recursive"],
    ["--dereference-recursive", "--dereference-recursive"],
    ["-d recurse", "-d"],
    ["--directories=recurse", "--directories=recurse"],
    ["-a", "-a"],
    ["--text", "--text"],
    ["--binary-files=text", "--binary-files=text"],
    ["--binary-files=binary", "--binary-files=binary"],
    ["--binary-files=without-match", "--binary-files=without-match"],
    ["-I", "-I"],
    ["-U", "-U"],
    ["--binary", "--binary"],
  ])("rejects grep %s", async (args, flag) => {
    await expect(
      parseShellSemantic(`grep ${args} needle f.d`),
    ).resolves.toEqual({
      ok: false,
      code: "unsupported_option",
      reason: `unsupported grep option ${flag}`,
    });
  });

  const { spawnSync } = processLike.getBuiltinModule("node:child_process") as {
    spawnSync: (
      file: string,
      args: string[],
      options: {
        cwd: string;
        encoding: "utf8";
        env: { PATH?: string; LC_ALL: string };
        input?: string;
      },
    ) => { status: number | null; stdout: string; stderr: string };
  };
  const { mkdtempSync, mkdirSync, writeFileSync, rmSync } =
    processLike.getBuiltinModule("node:fs") as {
      mkdtempSync: (prefix: string) => string;
      mkdirSync: (path: string) => void;
      writeFileSync: (path: string, data: string) => void;
      rmSync: (path: string, options: { recursive: true }) => void;
    };
  const { tmpdir } = processLike.getBuiltinModule("node:os") as {
    tmpdir: () => string;
  };

  it.each([
    {
      label: "directory",
      operands: ["directory.d"],
      status: 2,
      stderr: "grep: directory.d: Is a directory\n",
    },
    {
      label: "binary file",
      operands: ["binary.d"],
      status: 0,
      stderr: "grep: binary.d: binary file matches\n",
    },
    {
      label: "binary stdin",
      operands: [],
      input: "needle\0data\n",
      status: 0,
      stderr: "grep: (standard input): binary file matches\n",
    },
    {
      label: "text file",
      operands: ["text.d"],
      status: 0,
      stdout: "needle here\n",
    },
  ])("GNU grep keeps diagnostics off stdout for $label", (fixture) => {
    const cwd = mkdtempSync(`${tmpdir()}/cydo-grep-`);
    try {
      mkdirSync(`${cwd}/directory.d`);
      writeFileSync(`${cwd}/directory.d/matching.d`, "needle here\n");
      writeFileSync(`${cwd}/binary.d`, "needle\0data\n");
      writeFileSync(`${cwd}/text.d`, "skip this\nneedle here\n");
      const result = spawnSync("grep", ["needle", ...fixture.operands], {
        cwd,
        encoding: "utf8",
        env: { PATH: processLike.env.PATH, LC_ALL: "C" },
        input: fixture.input,
      });
      expect(result).toMatchObject({
        status: fixture.status,
        stdout: fixture.stdout ?? "",
        stderr: fixture.stderr ?? "",
      });
    } finally {
      rmSync(cwd, { recursive: true });
    }
  });
});

describe("search with missing operands", () => {
  const invocations = [
    "grep",
    "grep -n",
    "grep --line-number",
    "rg",
    "rg -n",
    "rg --line-number",
  ];

  it.each([
    ...invocations.map((invocation) => [invocation, invocation]),
    ["rg x", "rg"],
  ])("%s requires a pattern and file operand", async (command, invocation) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "missing_path",
      reason: `${invocation} requires exactly one pattern and one file operand`,
    });
  });

  it.each(invocations)(
    "cat f.d | %s requires a pattern",
    async (invocation) => {
      await expect(
        parseShellSemantic(`cat f.d | ${invocation}`),
      ).resolves.toEqual({
        ok: false,
        code: "missing_path",
        reason: `${invocation} requires exactly one pattern`,
      });
    },
  );
});

describe("batch 1 rg/sed/structured output plans", () => {
  it("classifies the exact reported command as a D context search", async () => {
    const result = await parseShellSemantic(
      'cd /mnt/local/moved/home/vladimir/work/.cydo/tasks/39201/worktree && grep -n "backfillHistoryBoundary" -B3 -A60 source/cydo/workflow/history/pipeline.d | sed -n 1,150p',
    );
    const filePath =
      "/mnt/local/moved/home/vladimir/work/.cydo/tasks/39201/worktree/source/cydo/workflow/history/pipeline.d";

    expect(result).toMatchObject({
      ok: true,
      value: {
        kind: "output",
        output: [fileRows(filePath, all, { kind: "grep", context: true })],
      },
    });
    assert(result.ok);
    expect(plan(result.value)).toEqual({
      version: 1,
      blocks: [
        {
          id: "0",
          format: {
            kind: "individual-lines",
            format: {
              kind: "line-number-prefixed",
              format: { kind: "content", language: "d" },
            },
          },
          location: {
            kind: "from-cursor",
            end: { kind: "end-of-output", requiresComplete: true },
            validator: "line-number-prefixed-with-context",
          },
        },
      ],
    });
  });

  it.each([
    ["grep -n pat -B3 -A60 f.d", "d"],
    ["grep -n -A 3 pat f.d", "d"],
    ["grep -n --context=2 pat f.d", "d"],
    ["grep -n --after-context 2 pat f.d", "d"],
    ["rg -n -A3 foo README.md", "markdown"],
    ["rg -n --context=3 foo README.md", "markdown"],
    ["cat f.d | grep -n -C1 pat", "d"],
    ["grep -n p -A2 f.d | head -5 | tail -2", "d"],
  ])("plans numbered context rows for %s", async (command, language) => {
    const result = await parseShellSemantic(command);
    expect(result).toMatchObject({
      ok: true,
      value: {
        kind: "output",
        output: [{ kind: "rows", numbering: { kind: "grep" } }],
      },
    });
    assert(result.ok);
    const block = plan(result.value)?.blocks[0];
    expect(block?.location).toMatchObject({
      validator: "line-number-prefixed-with-context",
    });
    expect(block?.format).toEqual({
      kind: "individual-lines",
      format: {
        kind: "line-number-prefixed",
        format: { kind: "content", language },
      },
    });
  });

  it.each([
    ["grep -n pat f.d -A", "-A"],
    ["grep -n -A x pat f.d", "-A"],
    ["grep -n -A -1 pat f.d", "-A"],
    ["grep -n -A9007199254740993 pat f.d", "-A9007199254740993"],
    [
      "grep -n --context=9007199254740993 pat f.d",
      "--context=9007199254740993",
    ],

    ["grep -n pat f.d --context", "--context"],
    ["grep -n --group-separator=x pat f.d", "--group-separator=x"],
    ["grep -nA3 pat f.d", "-nA3"],
    ["grep -n -H pat f.d", "-H"],
  ])("rejects %s and names the unsupported flag", async (command, flag) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "unsupported_option",
      reason: `unsupported grep option ${flag}`,
    });
  });

  it("supported rg -n emits search semantic and line-number plan", async () => {
    const r = await parseShellSemantic(
      'rg -n "formatGenericInput" web/src/components/ToolCall.tsx',
    );
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([
      fileRows("web/src/components/ToolCall.tsx", all, grep),
    ]);
    const v = r.value;
    expect(plan(v)?.blocks[0]?.id).toBe("0");
    expect(plan(v)?.blocks[0]?.location).toEqual({
      kind: "from-cursor",
      end: { kind: "end-of-output", requiresComplete: true },
      validator: "colon-line-number-prefixed",
    });
  });

  it("supported grep -n emits search semantic and line-number plan", async () => {
    const r = await parseShellSemantic(
      'grep -n "formatGenericInput" web/src/components/ToolCall.tsx',
    );
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([
      fileRows("web/src/components/ToolCall.tsx", all, grep),
    ]);
    const v = r.value;
    expect(plan(v)?.blocks[0]?.id).toBe("0");
    expect(plan(v)?.blocks[0]?.location).toEqual({
      kind: "from-cursor",
      end: { kind: "end-of-output", requiresComplete: true },
      validator: "colon-line-number-prefixed",
    });
  });

  it.each([
    ['rg -n "" README.md', "rg"],
    ['grep -n "" README.md', "grep"],
    ['cat README.md | rg -n ""', "rg"],
    ['cat README.md | grep -n ""', "grep"],
  ])("rejects an empty quoted pattern in %s", async (command, tool) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "variable_path",
      reason: `${tool} pattern must be non-empty`,
    });
  });

  it.each([
    ['rg -n x ""', "rg"],
    ['grep -n x ""', "grep"],
  ])("rejects an empty file operand in %s", async (command, tool) => {
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "variable_path",
      reason: `${tool} file operand must name a file`,
    });
  });

  it("unsupported rg forms reject", async () => {
    const bad = [
      "rg --json foo README.md",
      "rg -n foo .",
      "rg -n foo README.md package.json",
      "rg -n --column foo README.md",
      "rg -n --with-filename foo README.md",
      "rg -n --color=always foo README.md",
      "rg -n --replace=bar foo README.md",
    ];
    for (const cmd of bad) {
      const r = await parseShellSemantic(cmd);
      expect(r.ok).toBe(false);
    }
  });

  it("grep -n ... osthread.d | head keeps D highlighting", async () => {
    const r = await parseShellSemantic(
      'grep -n "cbDllUnload\\|ll_removeThread" /nix/store/ab1n7scnjf98w13jwz12r5lm43d30cj9-dmd-2.112.0/include/dmd/core/thread/osthread.d | head -15',
    );
    expect(r).toMatchObject({
      ok: true,
      value: {
        kind: "output",
        output: [{ kind: "rows", numbering: { kind: "grep" } }],
      },
    });
    assert(r.ok);
    expect(plan(r.value)?.blocks[0]?.format).toEqual({
      kind: "individual-lines",
      format: {
        kind: "line-number-prefixed",
        format: { kind: "content", language: "d" },
      },
    });
  });

  it("rg -n ... app.d | head remains a search", async () => {
    const r = await parseShellSemantic(
      'rg -n "sessionBroadcast" source/cydo/app.d | head -15',
    );
    expect(r).toMatchObject({
      ok: true,
      value: {
        kind: "output",
        output: [{ kind: "rows", numbering: { kind: "grep" } }],
      },
    });
  });

  it("unsupported search pipeline stage rejects", async () => {
    const r = await parseShellSemantic(
      "grep -n pattern source/cydo/app.d | unsupported",
    );
    expect(r.ok).toBe(false);
  });

  it("single sed read includes whole-output plan", async () => {
    const r = await parseShellSemantic("sed -n '1,20p' README.md");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([
      fileRows("README.md", { type: "lines", start: 1, end: 20 }),
    ]);
    expect(plan(r.value)?.blocks[0]?.id).toBe("0");
  });

  it("single sed svg read carries source file identity in output plan", async () => {
    const r = await parseShellSemantic(
      "sed -n '1,20p' /tmp/cydo-heredoc-render.svg",
    );
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(segmentsOf(r.value)).toEqual([
      fileRows("/tmp/cydo-heredoc-render.svg", {
        type: "lines",
        start: 1,
        end: 20,
      }),
    ]);
    expect(plan(r.value)?.blocks[0]?.document?.filePath).toBe(
      "/tmp/cydo-heredoc-render.svg",
    );
  });

  it("ls -l same-file && sed emits structured-output with listing + sed blocks", async () => {
    const r = await parseShellSemantic(
      "ls -l README.md && sed -n '1,20p' README.md",
    );
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(r.value.kind).toBe("output");
    const v = r.value;
    expect(plan(v)?.blocks.map((b: { id: string }) => b.id)).toEqual([
      "0",
      "1",
    ]);
    expect(plan(v)?.blocks[1]?.location).toEqual({
      kind: "from-cursor",
      end: { kind: "end-of-output", requiresComplete: true },
      validator: "non-empty",
    });
    expect(plan(v)?.blocks[1]?.document?.filePath).toBe("README.md");
  });

  it.each([
    "ls -l README.md; sed -n '1,20p' README.md",
    "ls -l README.md\nsed -n '1,20p' README.md",
  ])(
    "does not treat direct %j ls/sed boundaries as the exact readback",
    async (command) => {
      const r = await parseShellSemantic(command);
      expect(r.ok, command).toBe(false);
      assert(!r.ok);
      expect(r.code, command).toBe("unsupported_command");
    },
  );

  it("sed/printf multiline list emits unique-literal separator anchors", async () => {
    const cmd = [
      "sed -n '1,20p' /tmp/a.md",
      "printf '\\n--- spike ---\\n'",
      "sed -n '1,20p' /tmp/b.md",
    ].join("\n");
    const r = await parseShellSemantic(cmd);
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(r.value.kind).toBe("output");
    const sedBlock = plan(r.value)?.blocks.find((b) => b.id === "0");
    expect(sedBlock?.location).toEqual({
      kind: "from-cursor",
      end: { kind: "before-block", blockId: "1" },
      validator: "non-empty",
    });
    expect(
      plan(r.value)?.blocks.some(
        (b: { location: { kind: string } }) =>
          b.location.kind === "unique-literal",
      ),
    ).toBe(true);
  });

  it("sed/printf && list emits structured blocks for mixed readbacks", async () => {
    const cmd =
      "sed -n '1,40p' /tmp/cydo-heredoc-render.md && printf '\\n--- svg ---\\n' && sed -n '1,20p' /tmp/cydo-heredoc-render.svg";
    const r = await parseShellSemantic(cmd);
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(r.value.kind).toBe("output");
    expect(plan(r.value)?.blocks.map((b: { id: string }) => b.id)).toEqual([
      "0",
      "1",
      "2",
    ]);
    expect(plan(r.value)?.blocks[0]?.format).toEqual({
      kind: "content",
      language: "markdown",
    });
    expect(plan(r.value)?.blocks[0]?.document?.filePath).toBe(
      "/tmp/cydo-heredoc-render.md",
    );
    expect(plan(r.value)?.blocks[1]?.location).toEqual({
      kind: "unique-literal",
      text: "\n--- svg ---\n",
      include: "self",
    });
    expect(plan(r.value)?.blocks[2]?.format).toEqual({
      kind: "content",
      language: "xml",
    });
    expect(plan(r.value)?.blocks[2]?.document?.filePath).toBe(
      "/tmp/cydo-heredoc-render.svg",
    );
    expect(plan(r.value)?.blocks[2]?.location).toEqual({
      kind: "from-cursor",
      end: { kind: "end-of-output", requiresComplete: true },
      validator: "non-empty",
    });
  });

  it("plans a printf literal before the cat file rows", async () => {
    const r = await parseShellSemantic("printf '%s\\n' a b && cat a.md");
    assert(r.ok);
    expect(r.value.kind).toBe("output");
    expect(segmentsOf(r.value)).toEqual([literal("a\nb\n"), fileRows("a.md")]);
  });

  it("printf conversion forms are not accepted in structured sed/printf lists", async () => {
    const cmd = [
      "sed -n '1,20p' /tmp/a.md",
      "printf '%s\\n'",
      "sed -n '1,20p' /tmp/b.md",
    ].join("\n");
    const r = await parseShellSemantic(cmd);
    expect(r.ok).toBe(false);
  });

  it("wc -l && head -100 of same file emits 2-block plan", async () => {
    const r = await parseShellSemantic("wc -l file.md && head -100 file.md");
    expect(r.ok).toBe(true);
    assert(r.ok);
    expect(r.value.kind).toBe("output");
    expect(plan(r.value)?.blocks).toHaveLength(2);
    expect(plan(r.value)?.blocks.map((b: { id: string }) => b.id)).toEqual([
      "0",
      "1",
    ]);
    expect(plan(r.value)?.blocks[0]?.format).toEqual({
      kind: "content",
      language: "shell-output",
    });
    expect(plan(r.value)?.blocks[0]?.location).toEqual({
      kind: "from-cursor",
      end: { kind: "line-count", count: 1 },
      validator: "non-empty",
    });
    expect(plan(r.value)?.blocks[1]?.format).toEqual({
      kind: "content",
      language: "markdown",
    });
    expect(plan(r.value)?.blocks[1]?.location).toEqual({
      kind: "from-cursor",
      end: { kind: "end-of-output", requiresComplete: true },
      validator: "non-empty",
    });
    expect(plan(r.value)?.blocks[1]?.document?.filePath).toBe("file.md");
  });
});

describe("Unit 2 public shell semantic contracts", () => {
  it.each([
    "cd /tmp && python3 - <<'EOF'\nprint(1)\nEOF\ngit diff | cat",
    "cd /tmp && python3 - <<'EOF'\nprint(1)\nEOF",
    "env FOO=bar python3 - <<'PY'\nprint(1)\nPY",
    "cd /tmp && env FOO=bar python3 - <<'PY'\nprint(1)\nPY",
    "python3 - <<PY > out.json\nprint(1)\nPY",
  ])(
    "rejects a program-stdin heredoc as a semantic write: %j",
    async (command) => {
      await expect(parseShellSemantic(command)).resolves.toEqual(
        unsupportedHeredoc,
      );
    },
  );

  it.each([
    "cd /tmp && python3 -c 'print(1)'",
    "env FOO=bar python3 -c 'print(1)'",
    "cd /tmp && env FOO=bar python3 -c 'print(1)'",
  ])("rejects cd-prefix and environment Python forms: %s", async (command) => {
    await expect(parseShellSemantic(command)).resolves.toEqual(
      unsupportedScript(),
    );
  });

  it.each(["cat foo\\ bar*", "cat foo\\ bar?", "cat ~/foo\\ bar"])(
    "rejects mixed escaped and dynamic path operands: %s",
    async (command) => {
      const result = await parseShellSemantic(command);
      expect(result.ok, command).toBe(false);
    },
  );

  it.each([
    "cat operand >output.md <<EOF\nbody\nEOF",
    "cat -n >output.md <<EOF\nbody\nEOF",
  ])(
    "does not classify a cat heredoc with operands or options as a write: %s",
    async (command) => {
      const result = await parseShellSemantic(command);
      expect(result.ok ? result.value.kind : undefined, command).not.toBe(
        "write",
      );
    },
  );

  it("keeps an unsupported trailing ls pipeline out of cat heredoc steps", async () => {
    const command =
      "cat >output.md <<EOF\nbody\nEOF\nls -l output.md | sed -n '1,2p' output.md";
    const result = await parseShellSemantic(command);
    expect(result.ok).toBe(true);
    assert(result.ok);
    assert(result.value.kind === "write");
    expect(segmentsOf(result.value)).toBeUndefined();
  });

  it("classifies the exact trailing ls readback after a cat heredoc", async () => {
    const command =
      "cat >output.md <<EOF\nbody\nEOF\nls -l output.md && sed -n '1,2p' output.md";
    const result = await parseShellSemantic(command);
    expect(result.ok).toBe(true);
    assert(result.ok);
    assert(result.value.kind === "write");
    expect(segmentsOf(result.value)).toEqual([
      summaryLine(),
      fileRows("output.md", { type: "lines", start: 1, end: 2 }),
    ]);
    expect(plan(result.value)?.blocks.map((block) => block.id)).toEqual([
      "0",
      "1",
    ]);
  });

  it("classifies the exact trailing ls directory listing after a cat heredoc", async () => {
    const command = "cat >output.md <<EOF\nbody\nEOF\nls -1 src";
    const result = await parseShellSemantic(command);
    expect(result.ok).toBe(true);
    assert(result.ok);
    assert(result.value.kind === "write");
    expect(segmentsOf(result.value)).toBeUndefined();
  });

  it.each(["ls -1 src", "zsh -lc 'ls -1 src'", "bash -c 'ls -1 src' >out"])(
    "rejects standalone directory listing %s",
    async (command) => {
      expect(await parseShellSemantic(command)).toEqual({
        ok: false,
        code: "unsupported_command",
        reason:
          "only cat, nl, sed, head, tail, git, diff, and interpreters are recognized",
      });
    },
  );

  it.each([
    ["env -i python3 -c 'print(1)'", unsupportedScript()],
    [
      "env FOO=$BAR python3 -c 'print(1)'",
      unsupportedScript("nonliteral command"),
    ],
    ["FOO=one python3 -c 'print(1)'", unsupportedScript("nonliteral command")],
    ["FOO=$BAR python3 -c 'print(1)'", unsupportedScript("nonliteral command")],
    ["env FOO=bar", unsupportedScript()],
    ["env FOO=bar unknown-interpreter -c 'print(1)'", unsupportedScript()],
    ["env FOO=bar python3 -c 'print(1)' extra", unsupportedScript()],
    [
      "python3 -c 'print(1)' && python3 -c 'print(2)'",
      unsupportedScript("unsupported command in list: python3"),
    ],
    ["cd /tmp && python3 -c 'print(1)' | cat", unsupportedScript()],
  ])(
    "rejects unsupported environment or compound form: %s",
    async (command, rejection) => {
      await expect(parseShellSemantic(command)).resolves.toEqual(rejection);
    },
  );

  it.each([
    ["/usr/bin/cat README.md", "README.md"],
    ["cat 'README'\".md\"", "README.md"],
    ["cat 'a>b'", "a>b"],
    ["cat 'a|b'", "a|b"],
    ["cat 'cost$USD'", "cost$USD"],
    ["cat /tmp/project/README.md", "/tmp/project/README.md"],
  ] as const)(
    "normalizes literal command and path forms: %s",
    async (command, filePath) => {
      const result = await parseShellSemantic(command);
      expect(result.ok, command).toBe(true);
      assert(result.ok);
      expect(segmentsOf(result.value), command).toEqual([fileRows(filePath)]);
    },
  );

  it.each([
    'cat "$(pwd)/README.md"',
    'cat "README$SUFFIX"',
    "cat README$(suffix)",
    "cat >out.txt README.md",
  ])("rejects dynamic or post-redirect read operands: %s", async (command) => {
    const result = await parseShellSemantic(command);
    expect(result.ok, command).toBe(false);
  });

  it.each(["echo done; cat b", "echo done && cat b", "echo done\ncat b"])(
    "accepts normalized list boundaries: %s",
    async (command) => {
      const result = await parseShellSemantic(command);
      expect(result.ok, command).toBe(true);
      assert(result.ok);
      expect(result.value.kind, command).toBe("output");
      expect(segmentsOf(result.value), command).toHaveLength(2);
    },
  );

  it("keeps pipe lowering separate from conservative control operators", async () => {
    const pipe = await parseShellSemantic("cat a | head -1");
    expect(pipe).toMatchObject({
      ok: true,
      value: {
        kind: "output",
        output: [fileRows("a", { type: "head", count: 1 })],
      },
    });

    for (const command of [
      "cat a || cat b",
      "cat a |& cat b",
      "cat a & cat b",
      "cat a ;; cat b",
      "case x in x) cat a ;; esac",
      "if true; then cat a; fi",
      "cat '",
    ]) {
      const result = await parseShellSemantic(command);
      expect(result.ok, command).toBe(false);
    }
  });

  it("retains the OR list operator and its source span", async () => {
    const command = "cat a || cat b";
    const parsed = await loadParsedShellDocument(command);
    expect(parsed.ok).toBe(true);
    if (!parsed.ok) return;
    expect(parsed.document.program.children).toMatchObject([
      {
        kind: "list",
        operators: [{ kind: "or", text: "||", span: { start: 6, end: 8 } }],
      },
    ]);
  });

  it.each([
    ["if list", "if true; then echo x; fi && cat <<EOF\nbody\nEOF"],
    ["for list", "for x in x; do echo x; done && cat <<EOF\nbody\nEOF"],
    ["while list", "while true; do echo x; done && cat <<EOF\nbody\nEOF"],
    ["subshell list", "(echo x) && cat <<EOF\nbody\nEOF"],
    ["if pipeline", "if true; then echo x; fi | cat <<EOF\nbody\nEOF"],
    ["for pipeline", "for x in x; do echo x; done | cat <<EOF\nbody\nEOF"],
    ["while pipeline", "while true; do echo x; done | cat <<EOF\nbody\nEOF"],
    ["subshell pipeline", "(echo x) | cat <<EOF\nbody\nEOF"],
  ] as const)(
    "returns the unsupported-construct fallback after a leading opaque %s",
    async (_label, command) => {
      expect((await parseShellSemantic(command)).ok, command).toBe(false);
    },
  );

  it.each(["bash -c 'if'", "bash -c 'cat <<EOF'"] as const)(
    "keeps the failed Bash child fallback typed for %s",
    async (command) => {
      await expect(parseShellSemantic(command)).resolves.toEqual({
        ok: false,
        code: "unsupported_command",
        reason: "shell wrapper payload failed to parse",
      });
    },
  );

  it.each([
    "python3 -c 'print(1)'",
    "node -e 'console.log(1)'",
    "ruby -e 'puts 1'",
    "perl -e 'print 1'",
  ])("rejects an unsupported inline interpreter: %s", async (command) => {
    await expect(parseShellSemantic(command)).resolves.toEqual(
      unsupportedScript(),
    );
  });

  it("rejects a wrapped Python heredoc with a trailing redirect", async () => {
    const command = "bash -lc \"python3 - <<'PY'\nprint(1)\nPY\" 2>/dev/null";
    await expect(parseShellSemantic(command)).resolves.toEqual(
      unsupportedHeredoc,
    );
  });

  it("keeps direct multi-level wrappers unsupported while preserving nested source nodes", async () => {
    const command = `zsh -lc "bash -lc 'cat README.md'"`;
    const semantic = await parseShellSemantic(command);
    expect(semantic).toEqual({
      ok: false,
      code: "unsupported_command",
      reason:
        "only cat, nl, sed, head, tail, git, diff, and interpreters are recognized",
    });

    const parsed = await buildLoadedShellSourceTree(command);
    expect(parsed.text).toBe(command);
    const outer = parsed.segments.find((segment) => segment.kind === "embed");
    expect(outer?.kind).toBe("embed");
    if (!outer) return;
    expect(outer.content.text).toBe("bash -lc 'cat README.md'");
    const inner = outer.content.segments.find(
      (segment) => segment.kind === "embed",
    );
    expect(inner?.kind).toBe("embed");
    if (!inner) return;
    expect(inner.content.text).toBe("cat README.md");
  });

  it.each(["\n", "\r\n"] as const)(
    "rejects interpreter heredocs and recognizes cat writes with %j line endings",
    async (lineEnding) => {
      const body = 'print("$HOME | && <<")';
      const interpreterCommand = `python3 - <<'PY'${lineEnding}${body}${lineEnding}PY`;
      await expect(parseShellSemantic(interpreterCommand)).resolves.toEqual(
        unsupportedHeredoc,
      );
      const tree = await buildLoadedShellSourceTree(interpreterCommand);
      expect(tree.text).toBe(interpreterCommand);
      expect(tree.segments.find(({ kind }) => kind === "embed")).toMatchObject({
        presentation: { kind: "rich" },
        content: { language: "python", text: body },
      });

      const catCommand = `cat >output.py <<'EOF'${lineEnding}${body}${lineEnding}EOF`;
      await expect(parseShellSemantic(catCommand)).resolves.toEqual({
        ok: true,
        value: { kind: "write", command: catCommand, output: undefined },
      });
    },
  );

  it.each([
    "cat 2>error.log >output.py <<EOF\nbody\nEOF",
    "cat &>all.log <<EOF\nbody\nEOF",
    "cat 2>$ERR >output.py <<EOF\nbody\nEOF",
    "cat >> out.md <<'EOF'\nx\nEOF",
    "cat >&all.log <<EOF\nbody\nEOF",
    "cat 2>&1 >out.md <<EOF\nbody\nEOF",
  ])(
    "classifies a cat heredoc with a literal stdout file: %s",
    async (command) => {
      await expect(parseShellSemantic(command)).resolves.toEqual({
        ok: true,
        value: { kind: "write", command, output: undefined },
      });
    },
  );

  it.each([
    "cat >&1- <<EOF\nx\nEOF",
    "cat >out.md 2>&$((1))- <<EOF\nx\nEOF",
    "cat >out.md 3>&$fd- <<EOF\nx\nEOF",
    "cat >out.md 2>&$fd- <<EOF\nx\nEOF",
    "cat >out.md <&$fd- <<EOF\nx\nEOF",
    "cat <&file >out.md <<EOF\nx\nEOF",
    "cat >out.md >&+1- <<EOF\nx\nEOF",
    "cat >out.md 2>&file <<EOF\nx\nEOF",
  ])(
    "rejects unmodeled descriptor operands in a cat heredoc: %j",
    async (source) => {
      await expect(parseShellSemantic(source)).resolves.toMatchObject({
        ok: false,
        code: "unsafe_shell_syntax",
      });
    },
  );

  it.each([
    "cat 2>error.log <<EOF\nbody\nEOF",
    "cat >$OUT <<EOF\nbody\nEOF",
    "cat >output.py 1>&- <<EOF\nbody\nEOF",
  ])(
    "rejects cat heredoc without a known open stdout file: %s",
    async (command) => {
      const result = await parseShellSemantic(command);
      expect(result.ok, command).toBe(false);
    },
  );

  it.each([
    "cat >output.py 2<<EOF\nbody\nEOF",
    "cat >output.py {fd}<<EOF\nbody\nEOF",
    "cat >output.py 1<&0 <<EOF\nbody\nEOF",
    "cat >output.py <<EOF <in\nbody\nEOF",
    "cat >output.py <<EOF <&-\nbody\nEOF",
  ])(
    "does not classify a non-effective cat heredoc as a write: %s",
    async (command) => {
      const result = await parseShellSemantic(command);
      expect(result.ok ? result.value.kind : undefined, command).not.toBe(
        "write",
      );
    },
  );

  it.each(["cat >output.py <in <<EOF\nbody\nEOF"])(
    "classifies a cat write when its heredoc remains effective stdin: %s",
    async (command) => {
      const result = await parseShellSemantic(command);
      expect(result.ok, command).toBe(true);
      if (!result.ok) return;
      expect(result.value.kind, command).toBe("write");
    },
  );

  it.each([
    "cat >output.py 0<&1 <<EOF\nbody\nEOF",
    "cat >output.py 0<&- <<EOF\nbody\nEOF",
  ])(
    "keeps adjacent fd-zero cat redirect limitations typed: %s",
    async (command) => {
      await expect(parseShellSemantic(command), command).resolves.toMatchObject(
        {
          ok: false,
          code: "unsafe_shell_syntax",
        },
      );
    },
  );

  it("does not invent output steps for an unsupported trailing unit", async () => {
    const command = 'cat >output.py <<EOF\nbody\nEOF\nprintf "$OUT"';
    const result = await parseShellSemantic(command);
    expect(result.ok).toBe(true);
    assert(result.ok);
    assert(result.value.kind === "write");
    expect(segmentsOf(result.value)).toBeUndefined();
  });

  it("fails fast when a loader shortens the sole command unit", async () => {
    const command = "cat README.md";
    expect(command).toHaveLength(13);
    const loaded = await loadParsedShellDocument(command);
    expect(loaded.ok, command).toBe(true);
    if (!loaded.ok) return;
    const [unit] = loaded.document.program.children;
    if (
      loaded.document.program.children.length !== 1 ||
      unit?.kind !== "command" ||
      unit.span.end !== 13
    )
      throw new Error("test sole command unit is incomplete");

    const load = vi
      .spyOn(shellParser, "loadParsedShellDocument")
      .mockResolvedValue({
        ok: true,
        document: {
          ...loaded.document,
          program: {
            ...loaded.document.program,
            children: [{ ...unit, span: { ...unit.span, end: 12 } }],
          },
        },
      });
    try {
      await expect(parseShellSemantic(command)).rejects.toThrow(
        "parsed shell document invariant:",
      );
    } finally {
      load.mockRestore();
    }
  });

  it("fails fast before an ordinary read when a loader marks its argument synthetic", async () => {
    const command = "cat REVIEW-SYNTHETIC.md";
    const loaded = await loadParsedShellDocument(command);
    expect(loaded.ok, command).toBe(true);
    if (!loaded.ok) return;
    const record = loaded.document.commands[0];
    const argument = record?.arguments[0];
    const unit = loaded.document.program.children[0];
    if (
      loaded.document.commands.length !== 1 ||
      record === undefined ||
      record.arguments.length !== 1 ||
      argument === undefined ||
      argument.synthetic ||
      argument.word.kind !== "literal" ||
      argument.word.syntax === "synthetic" ||
      unit?.kind !== "command" ||
      unit.span.start !== 0 ||
      unit.span.end !== command.length
    )
      throw new Error("test ordinary argument record is incomplete");

    const corruptions: readonly Readonly<{
      label: string;
      document: ParsedShellDocument;
    }>[] = [
      {
        label: "ordinary argument marked synthetic",
        document: {
          ...loaded.document,
          commands: [
            {
              ...record,
              arguments: [{ ...argument, synthetic: true }],
            },
          ],
        },
      },
      {
        label: "synthetic marker with shortened sole command unit",
        document: {
          ...loaded.document,
          commands: [
            {
              ...record,
              arguments: [{ ...argument, synthetic: true }],
            },
          ],
          program: {
            ...loaded.document.program,
            children: [{ ...unit, span: { start: 0, end: 3 } }],
          },
        },
      },
    ];
    for (const corruption of corruptions) {
      const load = vi
        .spyOn(shellParser, "loadParsedShellDocument")
        .mockResolvedValue({ ok: true, document: corruption.document });
      try {
        await expect(
          parseShellSemantic(command),
          corruption.label,
        ).rejects.toThrow("parsed shell document invariant:");
      } finally {
        load.mockRestore();
      }
    }
  });

  it("fails fast on a malformed opaque unit", async () => {
    const command = "if true; then echo x; fi";
    const loaded = await loadParsedShellDocument(command);
    expect(loaded.ok, command).toBe(true);
    if (!loaded.ok) return;
    const opaque = loaded.document.program.children[0];
    if (
      loaded.document.program.children.length !== 1 ||
      opaque?.kind !== "opaque" ||
      opaque.nodeType !== "if_statement"
    )
      throw new Error("test opaque if document is incomplete");

    for (const [label, unit] of [
      ["empty node type", { ...opaque, nodeType: "" }],
      [
        "span outside the source",
        {
          ...opaque,
          span: { ...opaque.span, end: loaded.document.source.length + 1 },
        },
      ],
    ] as const) {
      const load = vi
        .spyOn(shellParser, "loadParsedShellDocument")
        .mockResolvedValue({
          ok: true,
          document: {
            ...loaded.document,
            program: {
              ...loaded.document.program,
              children: [unit],
            },
          },
        });
      try {
        await expect(parseShellSemantic(command), label).rejects.toThrow(
          "parsed shell document invariant:",
        );
      } finally {
        load.mockRestore();
      }
    }
  });

  it("fails fast before classifying an ordinary read with unlisted redirect ownership", async () => {
    const command = "cat README.md >/tmp/out4";
    const loaded = await loadParsedShellDocument(command);
    expect(loaded.ok).toBe(true);
    if (!loaded.ok) return;
    const redirect = loaded.document.redirects[0];
    if (redirect === undefined) throw new Error("test redirect missing");
    const load = vi
      .spyOn(shellParser, "loadParsedShellDocument")
      .mockResolvedValue({
        ok: true,
        document: {
          ...loaded.document,
          commands: loaded.document.commands.map((owner) =>
            owner.id === redirect.ownerId
              ? { ...owner, redirectIds: [] }
              : owner,
          ),
        },
      });
    try {
      await expect(parseShellSemantic(command)).rejects.toThrow(
        "parsed shell document invariant: redirect owner membership",
      );
    } finally {
      load.mockRestore();
    }
  });

  it("fails fast for command, member, and descriptor provenance before semantic policy", async () => {
    const expectInvariant = async (
      command: string,
      document: ParsedShellDocument,
      message: string,
    ): Promise<void> => {
      const load = vi
        .spyOn(shellParser, "loadParsedShellDocument")
        .mockResolvedValue({ ok: true, document });
      try {
        await expect(parseShellSemantic(command)).rejects.toThrow(message);
      } finally {
        load.mockRestore();
      }
    };

    const multiCommand = "echo hi; cat README.md";
    const multi = await loadParsedShellDocument(multiCommand);
    expect(multi.ok).toBe(true);
    if (!multi.ok) return;
    const [firstUnit, secondUnit] = multi.document.program.children;
    const [echoCommand, catCommand] = multi.document.commands;
    if (
      firstUnit?.kind !== "command" ||
      secondUnit?.kind !== "command" ||
      echoCommand === undefined ||
      catCommand === undefined
    )
      throw new Error("test multi-command document is incomplete");
    await expectInvariant(
      multiCommand,
      {
        ...multi.document,
        program: {
          ...multi.document.program,
          children: [
            { ...firstUnit, commandId: secondUnit.commandId },
            secondUnit,
          ],
        },
      },
      "parsed shell document invariant: command unit references",
    );
    await expectInvariant(
      multiCommand,
      {
        ...multi.document,
        commands: [{ ...echoCommand, name: catCommand.name }, catCommand],
      },
      "parsed shell document invariant: command name span",
    );
    await expectInvariant(
      multiCommand,
      {
        ...multi.document,
        commands: [
          { ...echoCommand, arguments: [catCommand.arguments[0]!] },
          catCommand,
        ],
      },
      "parsed shell document invariant: command argument span",
    );

    const narrowedCommand = "cat README.md >out";
    const narrowed = await loadParsedShellDocument(narrowedCommand);
    expect(narrowed.ok).toBe(true);
    if (!narrowed.ok) return;
    const narrowedRecord = narrowed.document.commands[0];
    if (narrowedRecord === undefined)
      throw new Error("test narrowed command is incomplete");
    await expectInvariant(
      narrowedCommand,
      {
        ...narrowed.document,
        commands: [
          {
            ...narrowedRecord,
            span: {
              start: narrowedRecord.span.start,
              end: narrowedRecord.name.rawSpan.end,
            },
          },
        ],
      },
      "parsed shell document invariant: command argument span",
    );

    const numericCommand = "cat 2>out";
    const numeric = await loadParsedShellDocument(numericCommand);
    expect(numeric.ok).toBe(true);
    if (!numeric.ok) return;
    const numericRedirect = numeric.document.redirects[0];
    const numericDescriptor =
      numericRedirect?.kind === "file" ? numericRedirect.descriptor : null;
    if (
      numericRedirect?.kind !== "file" ||
      numericDescriptor?.kind !== "number"
    )
      throw new Error("test numeric descriptor is incomplete");
    await expectInvariant(
      numericCommand,
      {
        ...numeric.document,
        redirects: [
          {
            ...numericRedirect,
            descriptor: { ...numericDescriptor, value: "1" },
          },
        ],
      },
      "parsed shell document invariant: redirect descriptor value",
    );
  });

  it("fails fast for redirect components and heredoc header anchors before semantic policy", async () => {
    const expectInvariant = async (
      command: string,
      document: ParsedShellDocument,
    ): Promise<void> => {
      const load = vi
        .spyOn(shellParser, "loadParsedShellDocument")
        .mockResolvedValue({ ok: true, document });
      try {
        await expect(parseShellSemantic(command)).rejects.toThrow(
          "parsed shell document invariant:",
        );
      } finally {
        load.mockRestore();
      }
    };

    const quotedCommand = 'cat <"in>out" <<EOF\nbody\nEOF';
    const quotedDestination = await loadParsedShellDocument(quotedCommand);
    expect(quotedDestination.ok).toBe(true);
    if (!quotedDestination.ok) return;
    const quotedRedirect = quotedDestination.document.redirects[0];
    if (
      quotedRedirect?.kind !== "file" ||
      quotedRedirect.destination?.kind !== "literal"
    )
      throw new Error("test quoted redirect is incomplete");
    const quotedOperatorStart = quotedCommand.indexOf(
      ">",
      quotedRedirect.destination.rawSpan.start,
    );
    if (quotedOperatorStart < quotedRedirect.destination.rawSpan.start)
      throw new Error("test quoted destination operator is missing");
    await expectInvariant(quotedCommand, {
      ...quotedDestination.document,
      redirects: quotedDestination.document.redirects.map((redirect) =>
        redirect.id === quotedRedirect.id
          ? {
              ...quotedRedirect,
              operator: ">",
              operatorSpan: {
                start: quotedOperatorStart,
                end: quotedOperatorStart + 1,
              },
            }
          : redirect,
      ),
    });

    const descriptorCommand = "cat 1>2 <<EOF\nbody\nEOF";
    const descriptorDestination =
      await loadParsedShellDocument(descriptorCommand);
    expect(descriptorDestination.ok).toBe(true);
    if (!descriptorDestination.ok) return;
    const descriptorRedirect = descriptorDestination.document.redirects[0];
    if (descriptorRedirect?.kind !== "file")
      throw new Error("test descriptor redirect is incomplete");
    const { descriptor, destination } = descriptorRedirect;
    if (descriptor?.kind !== "number" || destination?.kind !== "literal")
      throw new Error("test descriptor redirect is incomplete");
    expect(destination.value).toBe("2");
    expect(descriptor.value).toBe("1");
    await expectInvariant(descriptorCommand, {
      ...descriptorDestination.document,
      redirects: descriptorDestination.document.redirects.map((redirect) =>
        redirect.id === descriptorRedirect.id
          ? {
              ...descriptorRedirect,
              destination: {
                ...destination,
                rawSpan: descriptor.rawSpan,
                value: descriptor.value,
                projection: {
                  ...destination.projection,
                  span: descriptor.rawSpan,
                },
              },
            }
          : redirect,
      ),
    });

    const headerCases = [
      {
        command: "cd /tmp && python3 - <<EOF\nbody\nEOF",
        headerStart: (source: string) => source.indexOf("python3"),
      },
      {
        command: "mkdir output\ncat <<EOF\nbody\nEOF",
        headerStart: (source: string) => source.indexOf("mkdir"),
      },
      {
        command: "cat <<EOF\nbody\nEOF",
        headerStart: (source: string) => source.indexOf("<<"),
      },
    ] as const;
    for (const testCase of headerCases) {
      const loaded = await loadParsedShellDocument(testCase.command);
      expect(loaded.ok, testCase.command).toBe(true);
      if (!loaded.ok) return;
      const heredoc = loaded.document.redirects.find(
        (redirect) => redirect.kind === "heredoc",
      );
      if (heredoc === undefined)
        throw new Error("test heredoc redirect is missing");
      const headerStart = testCase.headerStart(testCase.command);
      if (headerStart < 0 || heredoc.headerSpan.start === headerStart)
        throw new Error("test heredoc anchor is incomplete");
      await expectInvariant(testCase.command, {
        ...loaded.document,
        redirects: loaded.document.redirects.map((redirect) =>
          redirect.id === heredoc.id
            ? {
                ...heredoc,
                headerSpan: { ...heredoc.headerSpan, start: headerStart },
              }
            : redirect,
        ),
      });
    }
  });

  it("fails fast for a file redirect payload transplanted from its later sibling before public semantic output", async () => {
    const expectInvariant = async (
      command: string,
      document: ParsedShellDocument,
    ): Promise<void> => {
      const load = vi
        .spyOn(shellParser, "loadParsedShellDocument")
        .mockResolvedValue({ ok: true, document });
      try {
        await expect(parseShellSemantic(command)).rejects.toThrow(
          "parsed shell document invariant:",
        );
      } finally {
        load.mockRestore();
      }
    };

    const redirectCommand = "cat >out.py 2>err.log <<EOF\nprint(1)\nEOF";
    const redirectDocument = await loadParsedShellDocument(redirectCommand);
    expect(redirectDocument.ok, redirectCommand).toBe(true);
    if (!redirectDocument.ok) return;
    const [firstRedirect, secondRedirect] = redirectDocument.document.redirects;
    if (
      firstRedirect?.kind !== "file" ||
      secondRedirect?.kind !== "file" ||
      firstRedirect.destination === null ||
      secondRedirect.destination === null
    )
      throw new Error("test paired file redirects are incomplete");
    const secondDestination = secondRedirect.destination;
    await expectInvariant(redirectCommand, {
      ...redirectDocument.document,
      redirects: redirectDocument.document.redirects.map((redirect) =>
        redirect.id === firstRedirect.id
          ? {
              ...firstRedirect,
              destination: secondDestination,
              span: {
                ...firstRedirect.span,
                end: secondDestination.rawSpan.end,
              },
            }
          : redirect,
      ),
    });
  });

  it("fails fast for co-mutated redirected-statement and heredoc header starts before public semantic output", async () => {
    const expectInvariant = async (
      command: string,
      document: ParsedShellDocument,
    ): Promise<void> => {
      const load = vi
        .spyOn(shellParser, "loadParsedShellDocument")
        .mockResolvedValue({ ok: true, document });
      try {
        await expect(parseShellSemantic(command)).rejects.toThrow(
          "parsed shell document invariant:",
        );
      } finally {
        load.mockRestore();
      }
    };

    const headerCommand =
      "mkdir -p output\n# neighboring trivia\ncat >out.py <<EOF\nprint(1)\nEOF";
    const headerDocument = await loadParsedShellDocument(headerCommand);
    expect(headerDocument.ok, headerCommand).toBe(true);
    if (!headerDocument.ok) return;
    const [firstUnit, secondUnit] = headerDocument.document.program.children;
    const heredoc = headerDocument.document.redirects.find(
      (redirect) => redirect.kind === "heredoc",
    );
    const commentStart = headerCommand.indexOf("# neighboring trivia");
    if (
      headerDocument.document.program.children.length !== 2 ||
      firstUnit?.kind !== "command" ||
      secondUnit?.kind !== "redirected_statement" ||
      heredoc === undefined ||
      commentStart < 0 ||
      secondUnit.span.start <= commentStart ||
      heredoc.headerSpan.start <= commentStart
    )
      throw new Error("test redirected statement header is incomplete");
    await expectInvariant(headerCommand, {
      ...headerDocument.document,
      program: {
        ...headerDocument.document.program,
        children: [
          firstUnit,
          {
            ...secondUnit,
            span: { ...secondUnit.span, start: commentStart },
          },
        ],
      },
      redirects: headerDocument.document.redirects.map((redirect) =>
        redirect.id === heredoc.id
          ? {
              ...heredoc,
              headerSpan: {
                ...heredoc.headerSpan,
                start: commentStart,
              },
            }
          : redirect,
      ),
    });
  });

  it("rejects an unterminated quote inside a Bash wrapper", async () => {
    await expect(parseShellSemantic('bash -c "cat \'"')).resolves.toEqual({
      ok: false,
      code: "unsupported_command",
      reason: "shell wrapper payload failed to parse",
    });
  });

  it("rejects a semicolon on the heredoc terminator line", async () => {
    const command = "cat >output.md <<EOF\nbody\nEOF;";
    await expect(loadParsedShellDocument(command)).resolves.toMatchObject({
      ok: false,
      reason: "invalid_heredoc",
      issue: "incomplete",
    });
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: false,
      code: "invalid_heredoc",
      reason: "shell parser rejected heredoc: incomplete",
    });
  });

  it("fails fast for a source-inconsistent cat program boundary", async () => {
    const command = "cat >output.md <<EOF\nbody\nEOF";
    const loaded = await loadParsedShellDocument(command);
    expect(loaded.ok).toBe(true);
    if (!loaded.ok) return;
    const load = vi
      .spyOn(shellParser, "loadParsedShellDocument")
      .mockResolvedValue({
        ok: true,
        document: {
          ...loaded.document,
          program: {
            ...loaded.document.program,
            boundaries: [
              {
                kind: "newline",
                text: "\n",
                span: { start: command.length, end: command.length },
              },
            ],
          },
        },
      });
    try {
      await expect(parseShellSemantic(command)).rejects.toThrow(
        "parsed shell document invariant: program boundary text",
      );
    } finally {
      load.mockRestore();
    }
  });

  it("maps malformed ordinary syntax and incomplete heredocs to typed results", async () => {
    await expect(parseShellSemantic("cat '")).resolves.toMatchObject({
      ok: false,
      code: "unsafe_shell_syntax",
    });
    await expect(
      parseShellSemantic("python3 - <<'EOF'\nprint(1)"),
    ).resolves.toMatchObject({
      ok: false,
      code: "invalid_heredoc",
    });
    for (const command of ["cat <<-EOF\nbody\nEOF", "cat <<$EOF\nbody\n$EOF"]) {
      await expect(parseShellSemantic(command)).resolves.toMatchObject({
        ok: false,
        code: "invalid_heredoc",
      });
    }
  });
});

it("classifies a recovered tee dash as a file write", async () => {
  const command = "tee - <<EOF >/dev/null\nprint(7)\nEOF";
  const parsed = await loadParsedShellDocument(command);
  if (!parsed.ok) throw new Error(JSON.stringify(parsed));
  expect(
    analyzeShellDocument(parsed.document, toolOutput).sources[0]?.sinks,
  ).toContainEqual({
    kind: "file",
    path: "-",
    mode: "overwrite",
  });
  expect(await parseShellSemantic(command)).toMatchObject({
    ok: true,
    value: { kind: "write" },
  });
});

it("rejects a Bash wrapper with an overflowing descriptor operand", async () => {
  expect(
    await parseShellSemantic("bash -c 'cat f.md' 2147483648>out"),
  ).toMatchObject({
    ok: false,
    code: "unsupported_command",
  });
});

it("rejects a signed descriptor-like operand inside a Bash wrapper", async () => {
  await expect(parseShellSemantic("bash -c 'cat -3<&0'")).resolves.toEqual({
    ok: false,
    code: "unsupported_command",
    reason: "shell wrapper payload failed to parse",
  });
});

describe("heredoc writer output context", () => {
  it.each([
    "cat >a.md >b.py <<'EOF'\nx\nEOF",
    "tee a.md <<'EOF'\nx\nEOF\nexec >b.rs",
  ])("does not credit an ambiguous output binding in %j", async (command) => {
    await expect(parseShellSemantic(command)).resolves.toMatchObject({
      ok: false,
      code: "unsupported_command",
    });
  });

  it("rejects tee whose inherited stdout is unknown after exec", async () => {
    await expect(
      parseShellSemantic("exec >b.rs; tee a.md <<'EOF'\nx\nEOF"),
    ).resolves.toMatchObject({ ok: false, code: "unsupported_command" });
  });

  it.each(["/dev/stdout", "/dev/stderr"])(
    "does not credit a cat redirect to %s as a file writer",
    async (device) => {
      const cat = `cat >${device} <<B\ny\nB`;
      for (const command of [
        cat,
        `cat >a <<A\nx\nA\n${cat}\nls -l a && sed -n '1,2p' a`,
      ]) {
        await expect(parseShellSemantic(command)).resolves.toMatchObject({
          ok: false,
          code: "unsupported_command",
        });
      }
    },
  );

  it.each(["/dev/stdout", "/dev/stderr"])(
    "omits trailing readback when tee echoes via %s",
    async (device) => {
      const command = `cat >a <<A\nx\nA\ntee b >${device} <<B\ny\nB\nls -l a && sed -n '1,2p' a`;
      await expect(parseShellSemantic(command)).resolves.toEqual({
        ok: true,
        value: { kind: "write", command, output: undefined },
      });
    },
  );
});

it.each(["tee f.md", "cat > f.md"])(
  "keeps the pipeline heredoc rejected when routed to %s",
  async (stage) => {
    const source = `cat <<'EOF' | ${stage}\nx\nEOF`;
    await expect(parseShellSemantic(source)).resolves.toEqual({
      ok: false,
      code: "unsupported_command",
      reason: "unsupported heredoc command",
    });
  },
);

it.each([
  "/dev/stdout",
  "/dev/stderr",
  "/dev/fd/1",
  "/dev/fd/2",
  "//dev/stdout",
  "/./dev/stdout",
  "/dev/../dev/stderr",
])(
  "rejects a file read through tee with the output alias %s",
  async (alias) => {
    await expect(
      parseShellSemantic(`cat f.md | tee ${alias} | cat`),
    ).resolves.toMatchObject({ ok: false });
  },
);

it.each(["/dev/tty", "/proc/self/fd/1", "//proc/self/fd/1"])(
  "rejects a file read through tee with the unsupported device %s",
  async (device) => {
    await expect(
      parseShellSemantic(`cat f.md | tee ${device} | cat`),
    ).resolves.toMatchObject({ ok: false });
  },
);

it("rejects a pipeline that mixes piped stdin and a file operand", async () => {
  await expect(
    parseShellSemantic("cat f.md | cat - g.md"),
  ).resolves.toMatchObject({ ok: false });
});

it.each(["/dev/null", "//dev//null"])(
  "preserves file rows when tee discards its copy to %s",
  async (target) => {
    const command = `cat f.md | tee ${target}`;
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: true,
      value: { kind: "output", command, output: [fileRows("f.md")] },
    });
  },
);

it.each([
  "cd / && echo ok 2>dev/stdout && cat f.md",
  "cat f.md 2>../../../../../../dev/stdout | cat",
  "cat f.md 2>dev/null | cat",
  "cd /dev && echo ok 2>stdout && cat f.md",
  "bash -c 'cat f.md' 2>dev/stdout",
])(
  "rejects read output mixed with a device redirect in %s",
  async (command) => {
    await expect(parseShellSemantic(command)).resolves.toMatchObject({
      ok: false,
      code: "redirection_on_read",
    });
  },
);

const nullHeredoc = "cat >null <<'EOF'\ntext\nEOF";
const teeHeredoc = "tee null >/dev/null <<'EOF'\ntext\nEOF";
const lineRange = { type: "lines", start: 1, end: 2 } as const;
const deviceWriteRejection = { ok: false, code: "unsupported_command" };
const deviceReadRejection = { ok: false, code: "redirection_on_read" };
const fileWrite = { ok: true, value: { kind: "write" } };
const fileOutput = { ok: true, value: { kind: "output" } };

it.each([
  [nullHeredoc, "dev", "/repo/dev", fileWrite],
  [nullHeredoc, "proc", "/repo/proc", fileWrite],
  [teeHeredoc, "dev", "/repo/dev", fileWrite],
  [teeHeredoc, "proc", "/repo/proc", fileWrite],
  ["cat f.md 2>stdout", "dev", "/repo/dev", fileOutput],
  ["bash -c 'cat f.md' 2>stdout", "dev", "/repo/dev", fileOutput],
  ["cat relative.md | tee relative-copy.md", "dev", "/repo/dev", fileOutput],
  ["cat f.md | tee stdout", "dev", "/repo/dev", fileOutput],
  [
    "ls -l f && sed -n '1,2p' /repo/sub/f",
    "sub",
    "/repo/sub",
    {
      ok: true,
      value: {
        kind: "output",
        output: [summaryLine(), fileRows("/repo/sub/f", lineRange)],
      },
    },
  ],
  [
    "cat >f.md <<EOF\n# Title\nEOF\nls -l f.md && sed -n '1,2p' /repo/sub/f.md",
    "sub",
    "/repo/sub",
    {
      ok: true,
      value: {
        kind: "write",
        output: [summaryLine(), fileRows("/repo/sub/f.md", lineRange)],
      },
    },
  ],
  ["cd ../dev && " + nullHeredoc, "sub", "/repo/sub", fileWrite],
  [nullHeredoc, "../../dev", "/dev", deviceWriteRejection],
  ["cat f.md 2>stdout", "../../dev", "/dev", deviceReadRejection],
] as const)(
  "resolves %j with workdir %s as with %s",
  async (command, relative, absolute, expectation) => {
    const expected = await parseShellSemantic(command, {
      agentCwd: "/repo",
      workdir: absolute,
    });
    expect(expected).toMatchObject(expectation);
    await expect(
      parseShellSemantic(command, { agentCwd: "/repo", workdir: relative }),
    ).resolves.toEqual(expected);
    if (relative === "dev")
      await expect(
        parseShellSemantic(command, { agentCwd: absolute, workdir: undefined }),
      ).resolves.toEqual(expected);
  },
);

it("uses conservative workdir resolution when the session cwd is unknown", async () => {
  const withCd = await parseShellSemantic("cd dev && " + nullHeredoc);
  expect(withCd).toMatchObject(deviceWriteRejection);
  await expect(
    parseShellSemantic(nullHeredoc, { agentCwd: undefined, workdir: "dev" }),
  ).resolves.toEqual(withCd);
});

it("rejects a home-relative cd", async () => {
  await expect(
    parseShellSemantic("cd ~/project && cat f.md"),
  ).resolves.toMatchObject({ ok: false });
});

describe("shellStartDirectory", () => {
  it.each([
    [undefined, ""],
    [{ agentCwd: "/repo", workdir: undefined }, "/repo"],
    [{ agentCwd: "/repo", workdir: "" }, "/repo"],
    [{ agentCwd: "/repo", workdir: "." }, "/repo"],
    [{ agentCwd: "/repo", workdir: "dev" }, "/repo/dev"],
    [{ agentCwd: "/repo", workdir: "dev/" }, "/repo/dev"],
    [{ agentCwd: "/repo", workdir: "../x" }, "/x"],
    [{ agentCwd: "/repo", workdir: "/abs" }, "/abs"],
    [{ agentCwd: "/repo", workdir: " " }, "/repo/ "],
    [{ agentCwd: "/repo", workdir: "~literal" }, "/repo/~literal"],
    [{ agentCwd: undefined, workdir: "dev" }, "dev"],
    [{ agentCwd: undefined, workdir: "/abs" }, "/abs"],
  ] as const)("resolves %j to %j", (start, value) => {
    expect(shellStartDirectory(start)).toEqual({ ok: true, value });
  });

  it.each(["~", "~/p", "local:/r", "wrk_x:/r", "gpu:~/r", "win:C:\\r"])(
    "rejects the workdir %s",
    (workdir) => {
      expect(shellStartDirectory({ agentCwd: "/repo", workdir })).toMatchObject(
        {
          ok: false,
          code: "unsafe_shell_syntax",
        },
      );
    },
  );

  it("throws on a non-absolute agent cwd", () => {
    expect(() =>
      shellStartDirectory({ agentCwd: "repo", workdir: "/abs" }),
    ).toThrow("Shell agent cwd must be absolute");
  });
});

it("rejects a standalone readback when matching would remove a parent segment", async () => {
  const command = "ls -l /r/f && sed -n '1,2p' /r/link/../f";
  await expect(parseShellSemantic(command)).resolves.toMatchObject({
    ok: false,
  });
});

it("matches standalone readback paths with different absolute spellings", async () => {
  const command = "ls -l /a//b/f.md && sed -n '1,2p' /a/./b/f.md";
  await expect(parseShellSemantic(command)).resolves.toEqual({
    ok: true,
    value: {
      kind: "output",
      command,
      output: [
        summaryLine(),
        fileRows("/a/b/f.md", { type: "lines", start: 1, end: 2 }),
      ],
    },
  });
});

it.each([
  ["cat >null", "cat >/dev/null"],
  ["cat >stdout", "cat >/dev/stdout"],
  ["tee null >/dev/null", "tee /dev/null >/dev/null"],
])(
  "resolves %s under the initial directory as %s",
  async (relative, absolute) => {
    const heredoc = " <<'EOF'\ntext\nEOF";
    const expected = await parseShellSemantic(absolute + heredoc);
    expect(expected.ok).toBe(false);
    await expect(
      parseShellSemantic(relative + heredoc, {
        agentCwd: undefined,
        workdir: "/dev",
      }),
    ).resolves.toEqual(expected);
  },
);

it("resolves a heredoc redirect after cd from the initial directory", async () => {
  const command = "cd /repo && cat >null <<'EOF'\ntext\nEOF";
  await expect(
    parseShellSemantic(command, { agentCwd: undefined, workdir: "/dev" }),
  ).resolves.toMatchObject({
    ok: true,
    value: { kind: "write" },
  });
});

it("rejects a wrapper redirect into stdout under the initial directory", async () => {
  await expect(
    parseShellSemantic("bash -c 'cat /tmp/f.md' 2>stdout", {
      agentCwd: undefined,
      workdir: "/dev",
    }),
  ).resolves.toMatchObject({ ok: false, code: "redirection_on_read" });
});

it.each(["cd /dev && echo ok 2>null && cat f.md", "cat f.md 2>err.log | cat"])(
  "preserves rows with a separate stderr target in %s",
  async (command) => {
    await expect(parseShellSemantic(command)).resolves.toMatchObject({
      ok: true,
      value: { kind: "output" },
    });
  },
);

it.each(["/dev/null/", "/dev/null/."])(
  "rejects a file read with stderr redirected to %s",
  async (target) => {
    await expect(
      parseShellSemantic(`cat f.md 2>${target} | cat`),
    ).resolves.toMatchObject({ ok: false, code: "redirection_on_read" });
  },
);

it.each(["//dev/null", "/./dev/null", "/dev//null"])(
  "preserves file rows with stderr discarded through %s",
  async (target) => {
    const command = `cat f.md 2>${target} | cat`;
    await expect(parseShellSemantic(command)).resolves.toEqual({
      ok: true,
      value: { kind: "output", command, output: [fileRows("f.md")] },
    });
  },
);
