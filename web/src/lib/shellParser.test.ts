import { captureShellFixtures } from "../test-support/shellPrefixFixtures";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import {
  configureTreeSitterAssets,
  type TreeSitterAssets,
} from "./treeSitterRuntime";
import { afterEach, beforeAll, describe, expect, it, vi } from "vitest";
import { waitFor } from "../test-support/waitFor";
import {
  nestedShellParserDocuments,
  shellParserCorpus,
} from "./fixtures/shellParserCorpus";
import type * as ShellParserTypes from "./shellParser";
import type * as TreeSitterTypes from "web-tree-sitter";
import type {
  ParseResult,
  ParsedShellDocument,
  ParsedShellOperator,
} from "./shellParser";

type ParsedShellWord = ParsedShellDocument["commands"][number]["name"];
type ParsedShellProjection = Extract<
  ParsedShellWord,
  { kind: "literal" }
>["projection"];
type ParsedShellUnit =
  | ParsedShellDocument["program"]
  | ParsedShellDocument["program"]["children"][number];
import type {
  ShellParserCorpusArgument,
  ShellParserCorpusCase,
  ShellParserCorpusCommand,
  ShellParserCorpusDocument,
  ShellParserCorpusProjection,
  ShellParserCorpusRedirect,
  ShellParserCorpusSpan,
  ShellParserCorpusUnit,
  ShellParserCorpusWord,
} from "./fixtures/shellParserCorpus";

type ShellParserModule = typeof ShellParserTypes;
type TreeSitterModule = typeof TreeSitterTypes;

type ProcessLike = {
  getBuiltinModule(name: string): unknown;
  on(
    event: "unhandledRejection",
    listener: (reason: unknown, promise: Promise<unknown>) => void,
  ): void;
  off(
    event: "unhandledRejection",
    listener: (reason: unknown, promise: Promise<unknown>) => void,
  ): void;
};

const processLike = (globalThis as typeof globalThis & { process: ProcessLike })
  .process;

let realLanguage: unknown;

async function freshShellParser(capture = true): Promise<{
  service: ShellParserModule;
  treeSitter: TreeSitterModule;
  assetRuntime: typeof import("./treeSitterRuntime");
}> {
  vi.doUnmock("web-tree-sitter");
  vi.resetModules();
  const [service, treeSitter, assetRuntime] = await Promise.all([
    import("./shellParser"),
    import("web-tree-sitter"),
    import("./treeSitterRuntime"),
  ]);
  return {
    service: capture
      ? {
          ...service,
          loadParsedShellDocument(source) {
            captureShellFixture(source);
            return service.loadParsedShellDocument(source);
          },
        }
      : service,
    treeSitter,
    assetRuntime,
  };
}

function deferred<T>(): {
  promise: Promise<T>;
  resolve(value: T): void;
  reject(reason: unknown): void;
} {
  let resolvePromise!: (value: T) => void;
  let rejectPromise!: (reason: unknown) => void;
  const promise = new Promise<T>((resolve, reject) => {
    resolvePromise = resolve;
    rejectPromise = reject;
  });
  return { promise, resolve: resolvePromise, reject: rejectPromise };
}

function expectSpan(
  source: string,
  actual: Readonly<{ start: number; end: number }>,
  expected: ShellParserCorpusSpan,
): void {
  expect(actual).toEqual({ start: expected.start, end: expected.end });
  expect(source.slice(expected.start, expected.end)).toBe(expected.text);
}

function expectProjection(
  source: string,
  actual: ParsedShellProjection,
  expected: ShellParserCorpusProjection,
): void {
  expectSpan(source, actual.span, expected.span);
  expect(actual.points).toEqual(expected.points);
}

function expectWord(
  source: string,
  actual: ParsedShellWord,
  expected: ShellParserCorpusWord,
): void {
  expect(actual.kind).toBe(expected.kind);
  expect(actual.syntax).toBe(expected.syntax);
  expectSpan(source, actual.rawSpan, expected.rawSpan);

  if (expected.kind === "literal") {
    if (actual.kind !== "literal") throw new Error("expected a literal word");
    expect(actual.value).toBe(expected.value);
    if (expected.projection === undefined) {
      throw new Error("literal fixture word is missing its projection");
    }
    expectProjection(source, actual.projection, expected.projection);
    return;
  }

  if (actual.kind !== "nonliteral")
    throw new Error("expected a nonliteral word");
  expect(actual.reason).toBe(expected.reason);
  expect(actual.nodeTypes).toEqual(expected.nodeTypes);
}

function expectArgument(
  source: string,
  actual: { word: ParsedShellWord; synthetic: boolean },
  expected: ShellParserCorpusArgument,
): void {
  expect(actual.synthetic).toBe(expected.synthetic);
  expectWord(source, actual.word, expected.word);
}

function expectOperator(
  source: string,
  actual: Readonly<{
    kind: string;
    text: string;
    span: Readonly<{ start: number; end: number }>;
  }>,
  expected: { kind: string; text: string; span: ShellParserCorpusSpan },
): void {
  expect(actual.kind).toBe(expected.kind);
  expect(actual.text).toBe(expected.text);
  expectSpan(source, actual.span, expected.span);
}

function expectBoundary(
  source: string,
  actual: Readonly<{
    kind: string;
    text: string;
    span: Readonly<{ start: number; end: number }>;
  }>,
  expected: { kind: string; text: string; span: ShellParserCorpusSpan },
): void {
  expect(actual.kind).toBe(expected.kind);
  expect(actual.text).toBe(expected.text);
  expectSpan(source, actual.span, expected.span);
}

function expectUnit(
  source: string,
  actual: ParsedShellUnit,
  expected: ShellParserCorpusUnit,
): void {
  expect(actual.kind).toBe(expected.kind);
  expectSpan(source, actual.span, expected.span);

  if (expected.kind === "program") {
    if (actual.kind !== "program") throw new Error("expected a program unit");
    if (expected.children === undefined || expected.boundaries === undefined) {
      throw new Error("program fixture is incomplete");
    }
    expect(actual.children).toHaveLength(expected.children.length);
    for (let i = 0; i < expected.children.length; i++) {
      expectUnit(source, actual.children[i]!, expected.children[i]!);
    }
    expect(actual.boundaries).toHaveLength(expected.boundaries.length);
    for (let i = 0; i < expected.boundaries.length; i++) {
      expectBoundary(source, actual.boundaries[i]!, expected.boundaries[i]!);
    }
    return;
  }

  if (expected.kind === "command") {
    if (actual.kind !== "command") throw new Error("expected a command unit");
    expect(actual.commandId).toBe(expected.commandId);
    return;
  }

  if (expected.kind === "redirected_statement") {
    if (actual.kind !== "redirected_statement") {
      throw new Error("expected a redirected statement unit");
    }
    if (expected.body === undefined || expected.redirectIds === undefined) {
      throw new Error("redirected statement fixture is incomplete");
    }
    expectUnit(source, actual.body, expected.body);
    expect(actual.redirectIds).toEqual(expected.redirectIds);
    return;
  }

  if (expected.kind === "list" || expected.kind === "pipeline") {
    if (actual.kind !== expected.kind)
      throw new Error("expected a compound unit");
    if (expected.children === undefined || expected.operators === undefined) {
      throw new Error("compound fixture is incomplete");
    }
    expect(actual.children).toHaveLength(expected.children.length);
    for (let i = 0; i < expected.children.length; i++) {
      expectUnit(source, actual.children[i]!, expected.children[i]!);
    }
    expect(actual.operators).toHaveLength(expected.operators.length);
    for (let i = 0; i < expected.operators.length; i++) {
      expectOperator(source, actual.operators[i]!, expected.operators[i]!);
    }
    return;
  }

  if (actual.kind !== "opaque") throw new Error("expected an opaque unit");
  expect(actual.nodeType).toBe(expected.nodeType);
  expect(actual.reason).toBe(expected.reason);
}

function expectCommand(
  source: string,
  actual: ParsedShellDocument["commands"][number],
  expected: ShellParserCorpusCommand,
): void {
  expect(actual.id).toBe(expected.id);
  expectSpan(source, actual.span, expected.span);
  expectWord(source, actual.name, expected.name);
  expect(actual.assignments).toHaveLength(expected.assignments.length);
  for (let i = 0; i < expected.assignments.length; i++) {
    const actualAssignment = actual.assignments[i]!;
    const expectedAssignment = expected.assignments[i]!;
    expectSpan(source, actualAssignment.span, expectedAssignment.span);
    expect(actualAssignment.name).toBe(expectedAssignment.name);
    expectSpan(source, actualAssignment.nameSpan, expectedAssignment.nameSpan);
    if (expectedAssignment.value === null) {
      expect(actualAssignment.value).toBeNull();
    } else {
      expect(actualAssignment.value).not.toBeNull();
      expectWord(source, actualAssignment.value!, expectedAssignment.value);
    }
  }
  expect(actual.arguments).toHaveLength(expected.arguments.length);
  for (let i = 0; i < expected.arguments.length; i++) {
    expectArgument(source, actual.arguments[i]!, expected.arguments[i]!);
  }
  expect(actual.redirectIds).toEqual(expected.redirectIds);
}

function expectRedirect(
  source: string,
  actual: ParsedShellDocument["redirects"][number],
  expected: ShellParserCorpusRedirect,
): void {
  expect(actual.kind).toBe(expected.kind);
  expect(actual.id).toBe(expected.id);
  expect(actual.ownerId).toBe(expected.ownerId);
  expectSpan(source, actual.span, expected.span);

  if (actual.kind === "file") {
    expect(expected.operator).toBeDefined();
    expect(actual.operator).toBe(expected.operator);
    expectSpan(source, actual.operatorSpan, expected.operatorSpan);
    const expectedDescriptor = expected.descriptor ?? null;
    expect(actual.descriptor).not.toBeUndefined();
    if (expectedDescriptor === null) {
      expect(actual.descriptor).toBeNull();
    } else {
      expect(actual.descriptor).not.toBeNull();
      const actualDescriptor = actual.descriptor!;
      expect(actualDescriptor.kind).toBe(expectedDescriptor.kind);
      expect(actualDescriptor.value).toBe(expectedDescriptor.value);
      expectSpan(source, actualDescriptor.rawSpan, expectedDescriptor.rawSpan);
    }
    if (expected.destination === undefined)
      throw new Error("file fixture is incomplete");
    if (expected.destination === null) {
      expect(actual.destination).toBeNull();
    } else {
      expect(actual.destination).not.toBeNull();
      expectWord(source, actual.destination!, expected.destination);
    }
    return;
  }

  expect(actual.operator).toBe(expected.operator);
  expectSpan(source, actual.operatorSpan, expected.operatorSpan);
  expect(actual.descriptor).toEqual(expected.descriptor ?? null);

  if (actual.kind === "herestring") {
    if (expected.value === undefined)
      throw new Error("herestring fixture is incomplete");
    expectWord(source, actual.value, expected.value);
    return;
  }

  if (
    expected.headerSpan === undefined ||
    expected.headerLineBreakSpan === undefined ||
    expected.delimiter === undefined ||
    expected.rawBodySpan === undefined ||
    expected.contentSpan === undefined ||
    expected.terminatorSpan === undefined ||
    expected.nestedRedirectIds === undefined ||
    expected.header === undefined
  ) {
    throw new Error("heredoc fixture is incomplete");
  }
  expectSpan(source, actual.headerSpan, expected.headerSpan);
  expectSpan(source, actual.headerLineBreakSpan, expected.headerLineBreakSpan);
  expect(actual.delimiter.value).toBe(expected.delimiter.value);
  expect(actual.delimiter.quoted).toBe(expected.delimiter.quoted);
  expectSpan(source, actual.delimiter.rawSpan, expected.delimiter.rawSpan);
  expectSpan(source, actual.rawBodySpan, expected.rawBodySpan);
  expectSpan(source, actual.contentSpan, expected.contentSpan);
  expectSpan(source, actual.terminatorSpan, expected.terminatorSpan);
  expect(actual.nestedRedirectIds).toEqual(expected.nestedRedirectIds);
  expect(actual.header.arguments).toHaveLength(
    expected.header.arguments.length,
  );
  for (let i = 0; i < expected.header.arguments.length; i++) {
    expectArgument(
      source,
      actual.header.arguments[i]!,
      expected.header.arguments[i]!,
    );
  }
}

function expectDocument(
  actual: ParsedShellDocument,
  expected: ShellParserCorpusDocument,
): void {
  expect(actual.source).toBe(expected.source);
  expectUnit(actual.source, actual.program, expected.program);
  expect(actual.commands).toHaveLength(expected.commands.length);
  for (let i = 0; i < expected.commands.length; i++) {
    expectCommand(actual.source, actual.commands[i]!, expected.commands[i]!);
  }
  expect(actual.redirects).toHaveLength(expected.redirects.length);
  for (let i = 0; i < expected.redirects.length; i++) {
    expectRedirect(actual.source, actual.redirects[i]!, expected.redirects[i]!);
  }
}

function expectCorpusCase(
  result: ParseResult,
  fixture: ShellParserCorpusCase,
): void {
  if (!fixture.expected.ok) {
    expect(result.ok).toBe(false);
    if (result.ok) return;
    expect(result.reason).toBe(fixture.expected.reason);
    if (result.reason === "parser_initialization_failed") {
      throw new Error("corpus fixture cannot expect initialization failure");
    }
    expect(result.issue).toBe(fixture.expected.issue);
    expectSpan(fixture.source, result.span, fixture.expected.span);
    return;
  }

  expect(result.ok).toBe(true);
  if (!result.ok) return;
  expectDocument(result.document, fixture.expected.document);
}

function expectPlainRepositoryData(
  value: unknown,
  seen = new Set<unknown>(),
): void {
  if (value === null || typeof value !== "object") return;
  if (seen.has(value)) return;
  seen.add(value);
  if (Array.isArray(value)) {
    for (const item of value) expectPlainRepositoryData(item, seen);
    return;
  }
  expect(Object.getPrototypeOf(value)).toBe(Object.prototype);
  for (const child of Object.values(value))
    expectPlainRepositoryData(child, seen);
}

function configureUrlService({
  assetRuntime,
  treeSitter,
}: Awaited<ReturnType<typeof freshShellParser>>) {
  const init = vi.spyOn(treeSitter.Parser, "init").mockResolvedValue(undefined);
  const languageLoad = vi
    .spyOn(treeSitter.Language, "load")
    .mockResolvedValue(realLanguage as never);
  const assets: TreeSitterAssets = {
    kind: "urls",
    runtime: "/assets/web-tree-sitter.wasm",
    languages: {
      bash: "/assets/tree-sitter-bash.wasm",
      javascript: "/assets/tree-sitter-javascript.wasm",
      python: "/assets/tree-sitter-python.wasm",
    },
  };
  assetRuntime.configureTreeSitterAssets(assets);
  return { init, languageLoad };
}

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});
const captureShellFixture = captureShellFixtures("shellParser");

async function freshRealByteService(
  capture = true,
): Promise<ShellParserModule> {
  const { service, assetRuntime } = await freshShellParser(capture);
  assetRuntime.configureTreeSitterAssets(installedTreeSitterBytes);
  return service;
}

it.each([
  ["cat -3<&0", 4, 6],
  ["cat -1>out", 4, 6],
  ["cat -1<<EOF\nx\nEOF", 4, 6],
  ["cat <<EOF | cat -3<&0\npass\nEOF", 16, 18],
  ["cat <<EOF | cat -3>f\npass\nEOF", 16, 18],
  ["cat <<EOF | cat -3<&0 </dev/null <&3 | python3\npass\nEOF", 16, 18],
] as const)(
  "rejects a signed word labeled as an fd in %j",
  async (source, start, end) => {
    const service = await freshRealByteService();
    await expect(service.loadParsedShellDocument(source)).resolves.toEqual({
      ok: false,
      reason: "unsafe_shell_syntax",
      issue: "signed_descriptor",
      span: { start, end },
    });
  },
);

const parsedShellDocumentInvariant = "parsed shell document invariant:";

async function loadRealDocument(
  service: ShellParserModule,
  source: string,
): Promise<ParsedShellDocument> {
  const result = await service.loadParsedShellDocument(source);
  expect(result.ok, source).toBe(true);
  if (!result.ok)
    throw new Error(
      `expected normalized document: ${source}: ${result.reason}`,
    );
  return result.document;
}

function expectParsedShellDocumentInvariant(
  service: ShellParserModule,
  document: ParsedShellDocument,
  label: string,
): void {
  expect(() => {
    service.assertValidParsedShellDocument(document);
  }, label).toThrow(parsedShellDocumentInvariant);
}

function opaqueUnits(
  unit: ParsedShellUnit,
): Extract<ParsedShellUnit, { kind: "opaque" }>[] {
  if (unit.kind === "opaque") return [unit];
  if (unit.kind === "redirected_statement") return opaqueUnits(unit.body);
  if (
    unit.kind === "program" ||
    unit.kind === "list" ||
    unit.kind === "pipeline"
  )
    return unit.children.flatMap(opaqueUnits);
  return [];
}

it("uses every failure position regardless of traversal order", async () => {
  const { earliestShellFailurePosition } = await import("./shellParser");
  const positions = [61, 75, 42, 19, 54];
  expect(earliestShellFailurePosition(positions)).toBe(19);
  expect(earliestShellFailurePosition([...positions].reverse())).toBe(19);
  expect(earliestShellFailurePosition([...positions, 0])).toBe(0);
  expect(earliestShellFailurePosition([])).toBeNull();
});

describe("shell parser service", { concurrent: false }, () => {
  it("normalizes all 4,000 commands in a long && chain", async () => {
    // A per-character sweep would repeatedly parse this generated 4,000-command chain.
    const service = await freshRealByteService(false);
    const source = Array(4_000).fill("true").join(" && ");
    const document = await loadRealDocument(service, source);

    expect(
      document.commands.map(({ name }) => ({
        value: name.kind === "literal" ? name.value : null,
        start: name.rawSpan.start,
        end: name.rawSpan.end,
      })),
    ).toEqual(
      Array.from({ length: 4_000 }, (_, index) => ({
        value: "true",
        start: index * 8,
        end: index * 8 + 4,
      })),
    );
  });

  it("keeps each redirect with its command in a long && chain", async () => {
    // A per-character sweep would repeatedly parse thousands of generated redirects.
    const service = await freshRealByteService(false);
    const destinations = Array.from(
      { length: 4_000 },
      (_, index) => `out-${index}`,
    );
    const source = destinations
      .map((destination) => `true >${destination}`)
      .join(" && ");
    const { commands, redirects } = await loadRealDocument(service, source);

    expect(commands).toHaveLength(destinations.length);
    expect(redirects).toHaveLength(destinations.length);
    for (const [index, command] of commands.entries()) {
      expect(command.name).toMatchObject({ kind: "literal", value: "true" });
      expect(command.redirectIds).toHaveLength(1);
      expect(
        redirects[command.redirectIds[0]!],
        `command ${index}`,
      ).toMatchObject({
        kind: "file",
        ownerId: command.id,
        operator: ">",
        destination: { kind: "literal", value: destinations[index] },
      });
    }
  });

  describe.each([
    ["LF", "\n"],
    ["CRLF", "\r\n"],
  ])("%s word continuations", (_lineEnding, newline) => {
    it.each([
      ["ASCII", "y"],
      ["Unicode", "漢字"],
      ["U+200B", "\u200by"],
      ["U+FEFF", "\ufeffy"],
    ])(
      "rejects a split quoted argument before %s",
      async (_wordKind, suffix) => {
        const service = await freshRealByteService();
        const prefix = 'cat "x"\\' + newline;
        // The continuation is elided, leaving the single argument x + suffix.
        await expect(
          service.loadParsedShellDocument(prefix + suffix),
        ).resolves.toMatchObject({
          ok: false,
          reason: "unsafe_shell_syntax",
          issue: "word_boundary",
          span: { start: prefix.length, end: prefix.length + suffix.length },
        });
      },
    );
  });

  it.each([
    "cat foo\\\n#bar",
    'cat "x"\\\n#bar',
    "cat a\\\n#",
    "cat a\\\n#bar file",
    "cat a\\\n#bar\n",
    'cat "x"\\\r\n#bar',
    'cat >"x"\\\n#bar',
    'cat <<<"x"\\\n#bar',
    'X="x"\\\n#bar\necho c',
    'cat $(echo "a"\\\n#b\n)',
    "echo $(cat a\\\n#bar\n)",
    "echo `cat a\\\n#bar\n`",
    'echo "$(cat a\\\n#bar\n)"',
    'echo "`cat a\\\n#bar\n`"',
  ])(
    "rejects a comment marker joined to a shell word in %j",
    async (source) => {
      const service = await freshRealByteService();
      // Bash treats the marker as part of the word when the continuation
      // is elided. The parser must reject a syntax tree that drops it.
      await expect(
        service.loadParsedShellDocument(source),
      ).resolves.toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "word_boundary",
      });
    },
  );

  it.each(["((1+2))", "for ((i=1+2; i<3; i++)); do cat a; done"])(
    "preserves arithmetic expressions in %j",
    async (source) => {
      const service = await freshRealByteService();
      await expect(
        service.loadParsedShellDocument(source),
      ).resolves.toMatchObject({
        ok: true,
      });
    },
  );

  it("accepts a separated comment after a line continuation", async () => {
    const service = await freshRealByteService();
    const document = await loadRealDocument(service, "cat a \\\n# comment\n");
    expect(document.commands).toHaveLength(1);
    expect(document.commands[0]?.arguments).toMatchObject([
      { word: { kind: "literal", value: "a" } },
    ]);
  });

  it("accepts operators adjacent to words across continuations", async () => {
    const service = await freshRealByteService();
    const document = await loadRealDocument(
      service,
      "cat a\\\n|head -n 1\\\n&&cat b",
    );
    expect(document.program.children).toMatchObject([
      {
        kind: "list",
        operators: [{ text: "&&" }],
        children: [
          {
            kind: "pipeline",
            operators: [{ text: "|" }],
            children: [{ kind: "command" }, { kind: "command" }],
          },
          { kind: "command" },
        ],
      },
    ]);
  });

  it.each([
    ["assignment and command name", 'X="x"\\\n漢字 arg'],
    ["redirected argument", 'cat >out "x"\\\n漢字'],
    ["here-string", 'cat <<<"x"\\\n漢字'],
    ["heredoc delimiter", "cat <<'EOF'\\\n漢字\nbody\nEOF\n"],
    ["assignment with an ideographic space", 'X="x"　cat foo'],
    ["redirect suffix with an ideographic space", 'cat >out "x"　y'],
    ["here-string with an ideographic space", 'cat <<<"x"　y'],
    [
      "heredoc delimiter with an ideographic space",
      "cat >out <<EOF　suffix\nbody\nEOF\n",
    ],
    ["quoted argument with NEL", 'cat "x"\u0085y'],
    ["trailing lone CR", "cat a\r"],
    ["leading VT", "cat \vb.md"],
  ])("rejects a mismatched %s in %j", async (_context, source) => {
    const service = await freshRealByteService();
    await expect(
      service.loadParsedShellDocument(source),
    ).resolves.toMatchObject({
      ok: false,
      reason: "unsafe_shell_syntax",
      issue: "word_boundary",
    });
  });

  it.each([
    ["VT", "\v"],
    ["FF", "\f"],
    ["lone CR", "\r"],
  ])(
    "rejects %s treated as whitespace between words",
    async (_separator, character) => {
      const service = await freshRealByteService();
      // Bash keeps the character as part of the single argument.
      await expect(
        service.loadParsedShellDocument(`cat a${character}b`),
      ).resolves.toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "word_boundary",
        span: { start: 5, end: 6 },
      });
    },
  );

  it("keeps bare and concatenated Unicode arguments with CRLF", async () => {
    const service = await freshRealByteService();
    const document = await loadRealDocument(
      service,
      'cat café "x"漢字 \\\r\n\u200by\ufeff\r\n',
    );
    expect(document.commands[0]?.arguments).toMatchObject(
      ["café", "x漢字", "\u200by\ufeff"].map((value) => ({
        word: { kind: "literal", value },
      })),
    );
  });

  it("joins a quoted redirect destination across a CRLF continuation", async () => {
    const service = await freshRealByteService();
    const document = await loadRealDocument(service, 'cat >"x"\\\r\n漢字');
    expect(document.redirects).toMatchObject([
      { kind: "file", destination: { kind: "literal", value: "x漢字" } },
    ]);
    expect(document.commands[0]?.arguments).toEqual([]);
  });

  it("keeps Unicode in a quoted here-string", async () => {
    const service = await freshRealByteService();
    const document = await loadRealDocument(service, 'cat <<<"x\u3000漢字"');
    expect(document.redirects).toMatchObject([
      { kind: "herestring", value: { kind: "literal", value: "x\u3000漢字" } },
    ]);
  });

  it("keeps a Unicode heredoc body with CRLF", async () => {
    const service = await freshRealByteService();
    const source = "cat <<'EOF'\r\nx\u3000漢字\r\nEOF";
    const document = await loadRealDocument(service, source);
    expect(document.redirects).toHaveLength(1);
    const redirect = document.redirects[0];
    expect(redirect?.kind).toBe("heredoc");
    if (redirect?.kind !== "heredoc") throw new Error("expected a heredoc");
    expect(redirect.delimiter).toMatchObject({ value: "EOF", quoted: true });
    expect(
      source.slice(redirect.rawBodySpan.start, redirect.rawBodySpan.end),
    ).toBe("x\u3000漢字\r\n");
  });

  it.each([
    ["an indented body", "cat <<EOF", "\n", "    body", "\n"],
    ["a blank-only body", "cat <<EOF", "\n", "", "\n"],
    ["a whitespace-only body", "cat <<EOF", "\n", " \t", "\n"],
    ["an escaped header newline", "cat <<EOF \\\n", "\n", "  body", "\n"],
    ["an indented CRLF body", "cat <<EOF", "\r\n", "  body", "\r\n"],
    ["CRLF after a comment", "cat <<EOF # hello", "\r\n", "  body", "\r\n"],
    ["CRLF after an argument", "cat <<EOF arg", "\r\n", "  body", "\r\n"],
    ["CRLF after a redirect", "cat <<EOF >out", "\r\n", "  body", "\r\n"],
    ["CRLF after a continuation", "cat <<EOF | cat", "\r\n", "  body", "\r\n"],
  ])(
    "preserves the heredoc source spans for %s",
    async (_label, header, headerLineBreak, content, bodyLineBreak) => {
      const rawBody = content + bodyLineBreak;
      const source = header + headerLineBreak + rawBody + "EOF";
      const service = await freshRealByteService();
      const document = await loadRealDocument(service, source);
      const [redirect] = document.redirects;
      if (redirect?.kind !== "heredoc") throw new Error("expected a heredoc");

      const bodyStart = header.length + headerLineBreak.length;
      expectSpan(document.source, redirect.headerSpan, {
        start: 0,
        end: header.length,
        text: header,
      });
      expectSpan(document.source, redirect.headerLineBreakSpan, {
        start: header.length,
        end: bodyStart,
        text: headerLineBreak,
      });
      expectSpan(document.source, redirect.rawBodySpan, {
        start: bodyStart,
        end: bodyStart + rawBody.length,
        text: rawBody,
      });
      expectSpan(document.source, redirect.contentSpan, {
        start: bodyStart,
        end: bodyStart + content.length,
        text: content,
      });
    },
  );

  it.each([
    [
      "cat > a.md <<A # comment\r\n  x\r\nA",
      "cat > a.md <<A # comment",
      "\r\n",
    ],
    ["cat > a.md <<A # c \\\nx\nA", "cat > a.md <<A # c \\", "\n"],
    ["cat > a.md <<A \\\n\nx\nA", "cat > a.md <<A \\\n", "\n"],
    ["cat > a.md \\\n<<A\nx\nA", "cat > a.md \\\n<<A", "\n"],
    ["cat <<A | grep x # c\r\nbody\r\nA", "cat <<A | grep x # c", "\r\n"],
  ])(
    "keeps the header line break and body start in %j",
    async (source, header, lineBreak) => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(service, source);
      const redirect = document.redirects.find(
        ({ kind }) => kind === "heredoc",
      );
      if (redirect?.kind !== "heredoc") throw new Error("expected a heredoc");
      const bodyStart = header.length + lineBreak.length;
      expectSpan(source, redirect.headerSpan, {
        start: 0,
        end: header.length,
        text: header,
      });
      expectSpan(source, redirect.headerLineBreakSpan, {
        start: header.length,
        end: bodyStart,
        text: lineBreak,
      });
      expect(redirect.rawBodySpan.start).toBe(bodyStart);
    },
  );

  it.each([
    ["cd d; \\\ncat > f.md <<A\nx\nA", "semicolon", ";", 4, 5],
    ["cd d \\\n\ncat > f.md <<A\nx\nA", "newline", "\n", 7, 8],
    ["a # c\r\nb", "newline", "\r\n", 5, 7],
  ])(
    "records only logical program boundaries in %j",
    async (source, kind, text, start, end) => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(service, source);
      expect(document.program.boundaries).toEqual([
        { kind, text, span: { start, end } },
      ]);
    },
  );

  it.each(["café.md", "漢字.md", "🧪.md"])(
    "normalizes the bare argument %s as a literal",
    async (path) => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(service, `cat ${path}`);

      expect(document.commands[0]?.arguments).toMatchObject([
        {
          word: {
            kind: "literal",
            value: path,
            rawSpan: { start: 4, end: 4 + path.length },
          },
        },
      ]);
    },
  );

  it.each(["café.md", "漢字.md", "🧪.md"])(
    "normalizes the bare redirect destination %s as a literal",
    async (path) => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(service, `cat >${path}`);

      expect(document.redirects).toMatchObject([
        {
          kind: "file",
          destination: {
            kind: "literal",
            value: path,
            rawSpan: { start: 5, end: 5 + path.length },
          },
        },
      ]);
    },
  );

  it.each([
    ["U+00A0", "\u00a0"],
    ["U+3000", "\u3000"],
  ])("matches Bash word boundaries around %s", async (_label, space) => {
    const service = await freshRealByteService();
    const source = `set -- left${space}right ${space} tail`;
    const { execFileSync } = processLike.getBuiltinModule(
      "node:child_process",
    ) as {
      execFileSync: (
        file: string,
        args: string[],
        options: { encoding: "utf8" },
      ) => string;
    };
    const bashOutput = execFileSync(
      "bash",
      ["--noprofile", "--norc", "-c", source + "\nprintf '%s\\0' \"$@\""],
      { encoding: "utf8" },
    );
    const bashArguments = bashOutput.split("\0").slice(0, -1);

    const document = await loadRealDocument(service, source);
    expect(document.commands[0]?.arguments).toMatchObject(
      ["--", ...bashArguments].map((value) => ({
        word: { kind: "literal", value },
      })),
    );
  });

  it("rejects a Unicode whitespace boundary that Bash keeps inside a word", async () => {
    const service = await freshRealByteService();
    const source = 'cat "x"\u3000y';

    await expect(
      service.loadParsedShellDocument(source),
    ).resolves.toMatchObject({
      ok: false,
      reason: "unsafe_shell_syntax",
      issue: "word_boundary",
      span: { start: 7, end: 9 },
    });
  });

  afterEach(() => {
    vi.restoreAllMocks();
    vi.doUnmock("web-tree-sitter");
  });

  it("initializes in real byte mode and deletes the parsed tree", async () => {
    const { service, treeSitter, assetRuntime } = await freshShellParser();
    const [runtime, bashLanguage] = await Promise.all([
      installedTreeSitterBytes.loadRuntime(),
      installedTreeSitterBytes.loadLanguage("bash"),
    ]);
    const loadRuntime = vi.fn(() => Promise.resolve(runtime));
    const loadLanguage = vi.fn(() => Promise.resolve(bashLanguage));
    const init = vi.spyOn(treeSitter.Parser, "init");
    const languageLoad = vi.spyOn(treeSitter.Language, "load");
    const parse = vi.spyOn(treeSitter.Parser.prototype, "parse");
    const deleteTree = vi.spyOn(treeSitter.Tree.prototype, "delete");

    assetRuntime.configureTreeSitterAssets({
      kind: "bytes",
      loadRuntime,
      loadLanguage,
    });
    const result = await service.loadParsedShellDocument("echo 😀");

    expect(result.ok).toBe(true);
    if (!result.ok) return;
    expect(result.document.program.span).toEqual({ start: 0, end: 7 });
    expect(loadRuntime).toHaveBeenCalledTimes(1);
    expect(loadLanguage).toHaveBeenCalledTimes(1);
    expect(runtime.slice(0, 4)).toEqual(new Uint8Array([0, 0x61, 0x73, 0x6d]));
    expect(bashLanguage.slice(0, 4)).toEqual(
      new Uint8Array([0, 0x61, 0x73, 0x6d]),
    );
    expect(init).toHaveBeenCalledTimes(1);
    const initOptions = init.mock.calls[0]?.[0] as
      | { wasmBinary?: Uint8Array }
      | undefined;
    expect(initOptions?.wasmBinary).toBe(runtime);
    expect(languageLoad).toHaveBeenCalledTimes(1);
    expect(languageLoad.mock.calls[0]?.[0]).toBe(bashLanguage);
    expect(parse).toHaveBeenCalledWith("echo 😀");
    expect(deleteTree).toHaveBeenCalledTimes(1);

    realLanguage = await (languageLoad.mock.results[0]!
      .value as Promise<unknown>);
  });

  it("guards configuration synchronously and retains one-time configuration", async () => {
    const first = await freshShellParser();
    expect(() => {
      first.service.preloadShellParser();
    }).toThrow("Tree-sitter assets are not configured");
    expect(() => {
      void first.service.loadParsedShellDocument("echo hi");
    }).toThrow("Tree-sitter assets are not configured");
    expect(() => {
      first.service.getCachedParsedShellDocument("echo hi");
    }).toThrow("Tree-sitter assets are not configured");

    const firstAssets: TreeSitterAssets = {
      kind: "urls",
      runtime: "runtime-one.wasm",
      languages: {
        bash: "bash-one.wasm",
        javascript: "javascript-one.wasm",
        python: "python-one.wasm",
      },
    };
    first.assetRuntime.configureTreeSitterAssets(firstAssets);
    expect(() => {
      first.assetRuntime.configureTreeSitterAssets(firstAssets);
    }).toThrow("Tree-sitter assets are already configured");
    expect(() => {
      first.assetRuntime.configureTreeSitterAssets({
        kind: "urls",
        runtime: "runtime-two.wasm",
        languages: {
          bash: "bash-two.wasm",
          javascript: "javascript-two.wasm",
          python: "python-two.wasm",
        },
      });
    }).toThrow("Tree-sitter assets are already configured");

    const second = await freshShellParser();
    const loadRuntime = vi.fn(() =>
      Promise.resolve(new Uint8Array([0, 0x61, 0x73, 0x6d])),
    );
    const loadLanguage = vi.fn(() =>
      Promise.resolve(new Uint8Array([0, 0x61, 0x73, 0x6d])),
    );
    const byteAssets: TreeSitterAssets = {
      kind: "bytes",
      loadRuntime,
      loadLanguage,
    };
    expect(second.service).not.toBe(first.service);
    second.assetRuntime.configureTreeSitterAssets(byteAssets);
    expect(loadRuntime).not.toHaveBeenCalled();
    expect(loadLanguage).not.toHaveBeenCalled();
    expect(() => {
      second.assetRuntime.configureTreeSitterAssets(byteAssets);
    }).toThrow("Tree-sitter assets are already configured");
    expect(() => {
      second.assetRuntime.configureTreeSitterAssets({
        kind: "bytes",
        loadRuntime: () =>
          Promise.resolve(new Uint8Array([0, 0x61, 0x73, 0x6d])),
        loadLanguage: () =>
          Promise.resolve(new Uint8Array([0, 0x61, 0x73, 0x6d])),
      });
    }).toThrow("Tree-sitter assets are already configured");
  });

  it("uses one URL initialization flight and validates locateFile", async () => {
    const { service, treeSitter, assetRuntime } = await freshShellParser();
    const initGate = deferred<undefined>();
    const init = vi
      .spyOn(treeSitter.Parser, "init")
      .mockImplementation(() => initGate.promise);
    const languageLoad = vi
      .spyOn(treeSitter.Language, "load")
      .mockResolvedValue(realLanguage as never);
    const parse = vi.spyOn(treeSitter.Parser.prototype, "parse");
    const deleteTree = vi.spyOn(treeSitter.Tree.prototype, "delete");
    assetRuntime.configureTreeSitterAssets({
      kind: "urls",
      runtime: "runtime-url.wasm",
      languages: {
        bash: "bash-language-url.wasm",
        javascript: "javascript-language-url.wasm",
        python: "python-language-url.wasm",
      },
    });

    const first = service.loadParsedShellDocument("echo hi");
    const second = service.loadParsedShellDocument("echo hi");
    expect(first).toBe(second);
    expect(init).toHaveBeenCalledTimes(1);
    const options = init.mock.calls[0]![0] as {
      locateFile(fileName: string): string;
    };
    expect(options.locateFile("web-tree-sitter.wasm")).toBe("runtime-url.wasm");
    expect(() => {
      options.locateFile("other.wasm");
    }).toThrow();

    initGate.resolve(undefined);
    const [firstResult, secondResult] = await Promise.all([first, second]);
    expect(firstResult).toBe(secondResult);
    expect(languageLoad).toHaveBeenCalledTimes(1);
    expect(languageLoad).toHaveBeenCalledWith("bash-language-url.wasm");
    expect(parse).toHaveBeenCalledTimes(1);
    expect(deleteTree).toHaveBeenCalledTimes(1);
  });

  it.each([
    {
      label: "runtime",
      runtime: new Uint8Array([0, 0x61, 0x73]),
      bash: new Uint8Array([0, 0x61, 0x73, 0x6d]),
    },
    {
      label: "grammar",
      runtime: new Uint8Array([0, 0x61, 0x73, 0x6d]),
      bash: new Uint8Array([1, 2, 3, 4]),
    },
  ])(
    "rejects an invalid $label WASM prefix before native initialization",
    async ({ runtime, bash }) => {
      const { service, treeSitter, assetRuntime } = await freshShellParser();
      const runtimeGate = deferred<Uint8Array>();
      const grammarGate = deferred<Uint8Array>();
      const loadRuntime = vi.fn(() => runtimeGate.promise);
      const loadLanguage = vi.fn(() => grammarGate.promise);
      const init = vi.spyOn(treeSitter.Parser, "init");
      const languageLoad = vi.spyOn(treeSitter.Language, "load");
      const parse = vi.spyOn(treeSitter.Parser.prototype, "parse");
      const deleteTree = vi.spyOn(treeSitter.Tree.prototype, "delete");
      assetRuntime.configureTreeSitterAssets({
        kind: "bytes",
        loadRuntime,
        loadLanguage,
      });

      const pending = service.loadParsedShellDocument("echo hi");
      runtimeGate.resolve(runtime);
      await runtimeGate.promise;
      expect(init).not.toHaveBeenCalled();
      expect(languageLoad).not.toHaveBeenCalled();
      grammarGate.resolve(bash);
      await expect(pending).resolves.toEqual({
        ok: false,
        reason: "parser_initialization_failed",
      });
      expect(init).not.toHaveBeenCalled();
      expect(languageLoad).not.toHaveBeenCalled();
      expect(parse).not.toHaveBeenCalled();
      expect(deleteTree).not.toHaveBeenCalled();
    },
  );

  it.each([
    {
      label: "runtime loader",
      phase: "runtime" as const,
      error: new Error("all CDN candidates failed"),
    },
    {
      label: "Parser.init",
      phase: "init" as const,
      error: new Error("init exploded"),
    },
    {
      label: "Language.load",
      phase: "language" as const,
      error: new Error("grammar load exploded"),
    },
  ])(
    "retains a typed initialization failure from the $label",
    async ({ phase, error }) => {
      const { service, treeSitter, assetRuntime } = await freshShellParser();
      const init = vi.spyOn(treeSitter.Parser, "init");
      const languageLoad = vi.spyOn(treeSitter.Language, "load");
      const loadRuntime = vi.fn(() => Promise.reject(error));
      const loadLanguage = vi.fn(() =>
        Promise.resolve(new Uint8Array([0, 0x61, 0x73, 0x6d])),
      );

      if (phase === "runtime") {
        assetRuntime.configureTreeSitterAssets({
          kind: "bytes",
          loadRuntime,
          loadLanguage,
        });
      } else {
        assetRuntime.configureTreeSitterAssets({
          kind: "urls",
          runtime: "runtime-url.wasm",
          languages: {
            bash: "bash-language-url.wasm",
            javascript: "javascript-language-url.wasm",
            python: "python-language-url.wasm",
          },
        });
        init.mockImplementation(
          phase === "init"
            ? () => Promise.reject(error)
            : () => Promise.resolve(),
        );
        languageLoad.mockImplementation(
          phase === "language"
            ? () => Promise.reject(error)
            : () => Promise.resolve(realLanguage as never),
        );
      }

      for (const source of Array.from({ length: 10 }, (_, i) => `echo ${i}`)) {
        await expect(service.loadParsedShellDocument(source)).resolves.toEqual({
          ok: false,
          reason: "parser_initialization_failed",
        });
      }
      if (phase === "runtime") {
        expect(loadRuntime).toHaveBeenCalledTimes(1);
        expect(loadLanguage).toHaveBeenCalledTimes(1);
        expect(init).not.toHaveBeenCalled();
      } else {
        expect(init).toHaveBeenCalledTimes(1);
        if (phase === "language") expect(languageLoad).toHaveBeenCalledTimes(1);
      }
    },
  );

  it("loads only the Bash grammar when preloading the shell parser", async () => {
    const { service, assetRuntime } = await freshShellParser();
    const loadLanguage = vi.fn(installedTreeSitterBytes.loadLanguage);
    assetRuntime.configureTreeSitterAssets({
      ...installedTreeSitterBytes,
      loadLanguage,
    });
    expect(loadLanguage).not.toHaveBeenCalled();

    service.preloadShellParser();
    expect(loadLanguage).toHaveBeenCalledExactlyOnceWith("bash");
    await assetRuntime.loadTreeSitterLanguage("bash");
    expect(loadLanguage).toHaveBeenCalledExactlyOnceWith("bash");
  });

  it("reports a preload rejection once without an unhandled rejection", async () => {
    const { service, treeSitter, assetRuntime } = await freshShellParser();
    const error = new Error("preload failed");
    const init = vi.spyOn(treeSitter.Parser, "init").mockRejectedValue(error);
    vi.spyOn(treeSitter.Language, "load").mockResolvedValue(
      realLanguage as never,
    );
    const consoleError = vi
      .spyOn(console, "error")
      .mockImplementation(() => undefined);
    const unhandled: unknown[] = [];
    const listener = (reason: unknown): void => {
      unhandled.push(reason);
    };
    processLike.on("unhandledRejection", listener);
    try {
      assetRuntime.configureTreeSitterAssets({
        kind: "urls",
        runtime: "runtime-url.wasm",
        languages: {
          bash: "bash-language-url.wasm",
          javascript: "javascript-language-url.wasm",
          python: "python-language-url.wasm",
        },
      });
      expect(() => {
        service.preloadShellParser();
      }).not.toThrow();
      expect(() => {
        service.preloadShellParser();
      }).not.toThrow();
      await waitFor(() => {
        expect(consoleError).toHaveBeenCalledWith(
          "Failed to preload shell parser",
          error,
        );
      });
      // Node emits unhandledRejection after the promise jobs for that turn.
      await new Promise<void>((resolve) => setTimeout(resolve, 0));
      expect(consoleError).toHaveBeenCalledTimes(1);
      expect(unhandled).toEqual([]);
      await expect(
        service.loadParsedShellDocument("echo later"),
      ).resolves.toEqual({
        ok: false,
        reason: "parser_initialization_failed",
      });
      expect(init).toHaveBeenCalledTimes(1);
      expect(consoleError).toHaveBeenCalledTimes(1);
    } finally {
      processLike.off("unhandledRejection", listener);
    }
  });

  it("caches exact source strings and shares pending work", async () => {
    const { service, treeSitter, assetRuntime } = await freshShellParser();
    const initGate = deferred<undefined>();
    const init = vi
      .spyOn(treeSitter.Parser, "init")
      .mockImplementation(() => initGate.promise);
    vi.spyOn(treeSitter.Language, "load").mockResolvedValue(
      realLanguage as never,
    );
    const parse = vi.spyOn(treeSitter.Parser.prototype, "parse");
    assetRuntime.configureTreeSitterAssets({
      kind: "urls",
      runtime: "runtime-url.wasm",
      languages: {
        bash: "bash-language-url.wasm",
        javascript: "javascript-language-url.wasm",
        python: "python-language-url.wasm",
      },
    });

    const pendingA = service.loadParsedShellDocument("echo hi");
    const pendingB = service.loadParsedShellDocument("echo hi");
    expect(pendingA).toBe(pendingB);
    initGate.resolve(undefined);
    const first = await pendingA;
    expect(service.getCachedParsedShellDocument("echo hi")).toBe(first);
    await service.loadParsedShellDocument("echo hi ");
    await service.loadParsedShellDocument("echo hi\n");
    expect(service.getCachedParsedShellDocument("echo hi ")).toBeDefined();
    expect(service.getCachedParsedShellDocument("echo hi\n")).toBeDefined();
    expect(parse).toHaveBeenCalledTimes(3);
    expect(await service.loadParsedShellDocument("echo hi")).toBe(first);
    expect(parse).toHaveBeenCalledTimes(3);
    expect(init).toHaveBeenCalledTimes(1);
  });

  it("evicts settled entries by true LRU order and never evicts pending entries", async () => {
    const firstService = await freshShellParser();
    const firstSetup = configureUrlService(firstService);
    const firstParse = vi.spyOn(
      firstService.treeSitter.Parser.prototype,
      "parse",
    );
    for (let i = 0; i < 8; i++)
      await firstService.service.loadParsedShellDocument(`echo ${i}`);
    const touched = firstService.service.getCachedParsedShellDocument("echo 0");
    expect(touched).toBeDefined();
    await firstService.service.loadParsedShellDocument("echo 8");
    expect(firstService.service.getCachedParsedShellDocument("echo 0")).toBe(
      touched,
    );
    expect(
      firstService.service.getCachedParsedShellDocument("echo 1"),
    ).toBeUndefined();
    expect(firstParse).toHaveBeenCalledTimes(9);
    expect(firstSetup.init).toHaveBeenCalledTimes(1);

    // Resetting modules leaves spies on the external parser in place.
    vi.restoreAllMocks();
    const secondService = await freshShellParser();
    const initGate = deferred<undefined>();
    const init = vi
      .spyOn(secondService.treeSitter.Parser, "init")
      .mockImplementation(() => initGate.promise);
    vi.spyOn(secondService.treeSitter.Language, "load").mockResolvedValue(
      realLanguage as never,
    );
    const parse = vi.spyOn(secondService.treeSitter.Parser.prototype, "parse");
    secondService.assetRuntime.configureTreeSitterAssets({
      kind: "urls",
      runtime: "runtime-url.wasm",
      languages: {
        bash: "bash-language-url.wasm",
        javascript: "javascript-language-url.wasm",
        python: "python-language-url.wasm",
      },
    });
    const pending = Array.from({ length: 9 }, (_, i) =>
      secondService.service.loadParsedShellDocument(`echo pending-${i}`),
    );
    const duplicate =
      secondService.service.loadParsedShellDocument("echo pending-0");
    expect(duplicate).toBe(pending[0]);
    initGate.resolve(undefined);
    await Promise.all(pending);
    expect(parse).toHaveBeenCalledTimes(9);
    expect(
      secondService.service.getCachedParsedShellDocument("echo pending-0"),
    ).toBeUndefined();
    expect(
      secondService.service.getCachedParsedShellDocument("echo pending-8"),
    ).toBeDefined();
    expect(init).toHaveBeenCalledTimes(1);
  });

  it("deletes native trees without parsing wrapper payloads", async () => {
    const fresh = await freshShellParser();
    const { service, treeSitter } = fresh;
    configureUrlService(fresh);
    const parse = vi.spyOn(treeSitter.Parser.prototype, "parse");
    const deleteTree = vi.spyOn(treeSitter.Tree.prototype, "delete");

    await service.loadParsedShellDocument("echo ok");
    await service.loadParsedShellDocument("echo a &&");
    await service.loadParsedShellDocument("cat <<EOF\nbody");
    const nested = await service.loadParsedShellDocument(
      "bash -c 'bash -c \"echo hi\"'",
    );

    expect(parse).toHaveBeenCalledTimes(4);
    expect(deleteTree).toHaveBeenCalledTimes(4);
    expect(parse.mock.calls.at(-1)?.[0]).toBe("bash -c 'bash -c \"echo hi\"'");
    expect(nested.ok).toBe(true);
    if (nested.ok) expectPlainRepositoryData(nested.document);
  });

  it("decodes only strict literal words and preserves projections", async () => {
    const service = await freshRealByteService();

    const escaped = await service.loadParsedShellDocument('echo "a\\"b"');
    expect(escaped.ok).toBe(true);
    if (escaped.ok) {
      const word = escaped.document.commands[0]!.arguments[0]!.word;
      expect(word).toMatchObject({
        kind: "literal",
        value: 'a"b',
        syntax: "string",
      });
      if (word.kind === "literal") {
        expectSpan(escaped.document.source, word.projection.span, {
          start: 6,
          end: 10,
          text: 'a\\"b',
        });
        expect(word.projection.points).toEqual([
          { child: 0, parent: 0 },
          { child: 1, parent: 1 },
          { child: 2, parent: 3 },
          { child: 3, parent: 4 },
        ]);
      }
    }

    const bridge = await service.loadParsedShellDocument(
      String.raw`echo 'a'\''b'`,
    );
    expect(bridge.ok).toBe(true);
    if (bridge.ok) {
      const word = bridge.document.commands[0]!.arguments[0]!.word;
      expect(word).toMatchObject({
        kind: "literal",
        value: "a'b",
        syntax: "concatenation",
      });
      if (word.kind === "literal")
        expect(word.projection.points).toEqual([
          { child: 0, parent: 0 },
          { child: 1, parent: 1 },
          { child: 2, parent: 5 },
          { child: 3, parent: 6 },
        ]);
    }

    const multiline =
      await service.loadParsedShellDocument('echo "line\ntext"');
    expect(multiline.ok).toBe(true);
    if (multiline.ok)
      expect(multiline.document.commands[0]!.arguments[0]!.word).toMatchObject({
        kind: "literal",
        value: "line\ntext",
      });

    const continued = await service.loadParsedShellDocument(
      'echo "a\\' + "\n" + 'b"',
    );
    expect(continued.ok).toBe(true);
    if (continued.ok)
      expect(continued.document.commands[0]!.arguments[0]!.word).toMatchObject({
        kind: "literal",
        value: "ab",
      });

    const glob = await service.loadParsedShellDocument("echo *");
    expect(glob.ok).toBe(true);
    if (glob.ok)
      expect(glob.document.commands[0]!.arguments[0]!.word).toMatchObject({
        kind: "nonliteral",
        reason: "unsafe_unquoted",
      });

    const dynamic = await service.loadParsedShellDocument(
      'echo "$(printf hi)" $((1+2))',
    );
    expect(dynamic.ok).toBe(true);
    if (dynamic.ok) {
      expect(dynamic.document.commands[0]!.arguments).toHaveLength(2);
      expect(dynamic.document.commands[0]!.arguments[0]!.word).toMatchObject({
        kind: "nonliteral",
        reason: "dynamic_child",
      });
      expect(dynamic.document.commands[0]!.arguments[1]!.word).toMatchObject({
        kind: "nonliteral",
        reason: "dynamic_child",
      });
    }

    const empty = await service.loadParsedShellDocument('zsh -lc ""');
    expect(empty.ok).toBe(true);
    if (empty.ok) {
      const payload = empty.document.commands[0]!.arguments[1]!.word;
      expect(payload.kind).toBe("literal");
      if (payload.kind !== "literal") return;
      expect(payload.value).toBe("");
      expectSpan(empty.document.source, payload.projection.span, {
        start: 9,
        end: 9,
        text: "",
      });
      expect(payload.projection.points).toEqual([{ child: 0, parent: 0 }]);
    }

    const crlf = await service.loadParsedShellDocument("cat <<EOF\r\nx\r\nEOF");
    expect(crlf.ok).toBe(true);
    if (crlf.ok) {
      expect(crlf.document.source.length).toBe(17);
      const heredoc = crlf.document.redirects[0];
      expect(heredoc?.kind).toBe("heredoc");
      if (heredoc?.kind === "heredoc") {
        expectSpan(crlf.document.source, heredoc.headerLineBreakSpan, {
          start: 9,
          end: 11,
          text: "\r\n",
        });
        expectSpan(crlf.document.source, heredoc.rawBodySpan, {
          start: 11,
          end: 14,
          text: "x\r\n",
        });
        expectSpan(crlf.document.source, heredoc.contentSpan, {
          start: 11,
          end: 12,
          text: "x",
        });
        expectSpan(crlf.document.source, heredoc.terminatorSpan, {
          start: 14,
          end: 17,
          text: "EOF",
        });
      }
    }

    const quotedDelimiter = await service.loadParsedShellDocument(
      'cat <<"EOF"\nx\nEOF',
    );
    expect(quotedDelimiter.ok).toBe(true);
    if (quotedDelimiter.ok) {
      const heredoc = quotedDelimiter.document.redirects[0];
      expect(heredoc?.kind).toBe("heredoc");
      if (heredoc?.kind === "heredoc")
        expect(heredoc.delimiter).toMatchObject({
          value: "EOF",
          quoted: true,
        });
    }

    const descriptor = await service.loadParsedShellDocument(
      "echo hi <in 2>err >out",
    );
    expect(descriptor.ok).toBe(true);
    if (descriptor.ok) {
      expect(descriptor.document.redirects).toHaveLength(3);
      expect(
        descriptor.document.redirects.map((redirect) => redirect.kind),
      ).toEqual(["file", "file", "file"]);
      const [input, errorOutput, output] = descriptor.document.redirects;
      if (input?.kind === "file") {
        expectSpan(descriptor.document.source, input.span, {
          start: 8,
          end: 11,
          text: "<in",
        });
        expect(input.operator).toBe("<");
        expect(input.destination?.kind).toBe("literal");
        if (input.destination?.kind === "literal")
          expect(input.destination.value).toBe("in");
      }
      if (errorOutput?.kind === "file") {
        expectSpan(
          descriptor.document.source,
          errorOutput.descriptor!.rawSpan,
          {
            start: 12,
            end: 13,
            text: "2",
          },
        );
        expect(errorOutput.operator).toBe(">");
        expect(errorOutput.destination?.kind).toBe("literal");
        if (errorOutput.destination?.kind === "literal")
          expect(errorOutput.destination.value).toBe("err");
      }
      if (output?.kind === "file")
        expect(output.destination?.kind).toBe("literal");
    }
  });

  it("normalizes literal command arguments and escaped wrapper paths", async () => {
    const service = await freshRealByteService();
    const cases = [
      {
        source: "head -25",
        arguments: [{ value: "-25", start: 5, end: 8 }],
      },
      {
        source: "nl -w 4",
        arguments: [
          { value: "-w", start: 3, end: 5 },
          { value: "4", start: 6, end: 7 },
        ],
      },
      {
        source: "git diff HEAD~1",
        arguments: [
          { value: "diff", start: 4, end: 8 },
          { value: "HEAD~1", start: 9, end: 15 },
        ],
      },
      {
        source: "git log -p -1",
        arguments: [
          { value: "log", start: 4, end: 7 },
          { value: "-p", start: 8, end: 10 },
          { value: "-1", start: 11, end: 13 },
        ],
      },
    ] as const;
    for (const { source, arguments: expectedArguments } of cases) {
      const result = await service.loadParsedShellDocument(source);
      expect(result.ok, source).toBe(true);
      if (!result.ok) continue;
      const command = result.document.commands[0]!;
      expect(command.arguments).toHaveLength(expectedArguments.length);
      expect(
        command.arguments.map((argument) =>
          argument.word.kind === "literal" ? argument.word.value : null,
        ),
        source,
      ).toEqual(expectedArguments.map(({ value }) => value));

      for (const expected of expectedArguments) {
        const argument = command.arguments.find(
          (candidate) => candidate.word.rawSpan.start === expected.start,
        );
        expect(argument, source).toBeDefined();
        if (argument === undefined) continue;
        const word = argument.word;
        expect(word, source).toMatchObject({
          kind: "literal",
          value: expected.value,
          rawSpan: { start: expected.start, end: expected.end },
        });
        if (word.kind !== "literal") continue;
        expectSpan(result.document.source, word.rawSpan, {
          start: expected.start,
          end: expected.end,
          text: expected.value,
        });
        expectProjection(result.document.source, word.projection, {
          span: {
            start: expected.start,
            end: expected.end,
            text: expected.value,
          },
          points: [
            { child: 0, parent: 0 },
            {
              child: expected.value.length,
              parent: expected.value.length,
            },
          ],
        });
      }
    }

    for (const source of ["cat ~", "cat ~/README.md", "cat ~user/README.md"]) {
      const result = await service.loadParsedShellDocument(source);
      expect(result.ok, source).toBe(true);
      if (result.ok)
        expect(result.document.commands[0]!.arguments[0]!.word).toMatchObject({
          kind: "nonliteral",
          reason: "unsafe_unquoted",
        });
    }

    const escapedWrapper =
      "/run/current-system/sw/bin/zsh -lc \"cat > /tmp/a\\\\b.md <<'EOF'\n# T\nEOF\"";
    const escapedResult = await service.loadParsedShellDocument(escapedWrapper);
    expect(escapedResult.ok).toBe(true);
    if (escapedResult.ok) {
      const payload = escapedResult.document.commands[0]!.arguments[1]!.word;
      expect(payload.kind).toBe("literal");
      if (payload.kind !== "literal") return;
      const child = await service.loadParsedShellDocument(payload.value);
      expect(child.ok).toBe(true);
      if (!child.ok) return;
      const redirect = child.document.redirects.find(
        (candidate) => candidate.kind === "file",
      );
      expect(redirect?.kind).toBe("file");
      if (redirect?.kind !== "file" || redirect.destination === null) return;
      const destination = redirect.destination;
      expect(destination).toMatchObject({
        kind: "literal",
        value: "/tmp/ab.md",
      });
      if (destination.kind === "literal") {
        const childSource = child.document.source;
        expect(childSource).toBe("cat > /tmp/a\\b.md <<'EOF'\n# T\nEOF");
        expectSpan(childSource, destination.rawSpan, {
          start: 6,
          end: 17,
          text: "/tmp/a\\b.md",
        });
        expectProjection(childSource, destination.projection, {
          span: {
            start: 6,
            end: 17,
            text: "/tmp/a\\b.md",
          },
          points: [
            { child: 0, parent: 0 },
            { child: 6, parent: 6 },
            { child: 7, parent: 8 },
            { child: 10, parent: 11 },
          ],
        });
      }
    }

    for (const source of [
      "cat foo\\ bar*",
      "cat foo\\ bar?",
      "cat ~/foo\\ bar",
    ]) {
      const result = await service.loadParsedShellDocument(source);
      expect(result.ok, source).toBe(true);
      if (result.ok)
        expect(result.document.commands[0]!.arguments[0]!.word).toMatchObject({
          kind: "nonliteral",
          reason: "unsafe_unquoted",
        });
    }

    const glob = await service.loadParsedShellDocument("cat *");
    expect(glob.ok).toBe(true);
    if (glob.ok)
      expect(glob.document.commands[0]!.arguments[0]!.word).toMatchObject({
        kind: "nonliteral",
        reason: "unsafe_unquoted",
      });
    await expect(
      service.loadParsedShellDocument("cat trailing\\"),
    ).resolves.toMatchObject({
      ok: false,
      reason: "unsafe_shell_syntax",
    });
  });

  it("normalizes file redirect destinations as literal words", async () => {
    const service = await freshRealByteService();
    const cases = [
      {
        source: "cat 2>&1",
        operator: ">&",
        descriptor: "2",
        destination: { syntax: "word", value: "1" },
      },
      {
        source: "cat 1>/tmp/output.py",
        operator: ">",
        descriptor: "1",
        destination: { syntax: "word", value: "/tmp/output.py" },
      },
      {
        source: "cat 3>/tmp/output.py",
        operator: ">",
        descriptor: "3",
        destination: { syntax: "word", value: "/tmp/output.py" },
      },
      {
        source: "cat 4<&3",
        operator: "<&",
        descriptor: "4",
        destination: { syntax: "word", value: "3" },
      },
      {
        source: 'cat 2>&"1"',
        operator: ">&",
        descriptor: "2",
        destination: { syntax: "string", value: "1" },
      },
      {
        source: "cat 2>&'0'2",
        operator: ">&",
        descriptor: "2",
        destination: { syntax: "concatenation", value: "02" },
      },
      {
        source: 'cat 10>/tmp/output.py 4<&"03"',
        operator: ">",
        descriptor: "10",
        destination: { syntax: "word", value: "/tmp/output.py" },
      },
      {
        source: 'cat 10>/tmp/output.py 4<&"03"',
        operator: "<&",
        descriptor: "4",
        destination: { syntax: "string", value: "03" },
      },
      {
        source: 'cat >"2"',
        operator: ">",
        descriptor: null,
        destination: { syntax: "string", value: "2" },
      },
      {
        source: "cat >>'03'",
        operator: ">>",
        descriptor: null,
        destination: { syntax: "raw_string", value: "03" },
      },
      {
        source: 'cat >|"000"',
        operator: ">|",
        descriptor: null,
        destination: { syntax: "string", value: "000" },
      },
      {
        source: 'cat &>"2"',
        operator: "&>",
        descriptor: null,
        destination: { syntax: "string", value: "2" },
      },
      {
        source: "cat &>>'03'",
        operator: "&>>",
        descriptor: null,
        destination: { syntax: "raw_string", value: "03" },
      },
    ] as const;

    for (const testCase of cases) {
      const result = await service.loadParsedShellDocument(testCase.source);
      expect(result.ok, testCase.source).toBe(true);
      if (!result.ok) continue;

      const redirects = result.document.redirects.filter(
        (redirect) => redirect.kind === "file",
      );
      const redirect = redirects.find(
        (candidate) => candidate.operator === testCase.operator,
      );
      expect(redirect, testCase.source).toBeDefined();
      if (redirect === undefined) continue;

      const descriptor =
        redirect.descriptor === null
          ? null
          : testCase.source.slice(
              redirect.descriptor.rawSpan.start,
              redirect.descriptor.rawSpan.end,
            );
      const destination =
        redirect.destination === null
          ? null
          : {
              kind: redirect.destination.kind,
              syntax: redirect.destination.syntax,
              value:
                redirect.destination.kind === "literal"
                  ? redirect.destination.value
                  : null,
            };
      expect({ descriptor, destination }).toEqual({
        descriptor: testCase.descriptor,
        destination: {
          kind: "literal",
          ...testCase.destination,
        },
      });
    }
  });

  it("rejects variable descriptors as unsafe shell syntax", async () => {
    const service = await freshRealByteService();
    for (const source of [
      "cat {fd}>out",
      "{fd}<in",
      "{fd}>&1",
      "{fd}<&0",
      "cat >a {fd}>b",
    ]) {
      await expect(
        service.loadParsedShellDocument(source),
      ).resolves.toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "error_node",
      });
    }
  });

  it("rejects variable descriptor heredocs as unsafe shell syntax", async () => {
    const service = await freshRealByteService();
    for (const source of [
      "cat {fd}<<EOF\nprint(1)\nEOF",
      "{fd}<<EOF\nprint(1)\nEOF",
      "{fd}<<<x",
    ]) {
      await expect(
        service.loadParsedShellDocument(source),
      ).resolves.toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "error_node",
      });
    }
  });

  it("rejects atomic variable closes as unsafe shell syntax", async () => {
    const service = await freshRealByteService();
    await expect(
      service.loadParsedShellDocument('cat {fd}>&-"" extra'),
    ).resolves.toMatchObject({
      ok: false,
      reason: "unsafe_shell_syntax",
      issue: "error_node",
    });
  });

  it("rejects atomic closes as unsafe shell syntax", async () => {
    const service = await freshRealByteService();
    for (const source of ["cat >&- x", "cat <&- x", "bash -c 'echo x' >&- x"]) {
      await expect(
        service.loadParsedShellDocument(source),
      ).resolves.toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "error_node",
      });
    }
  });

  it.each([
    "cat >&1-",
    "cat 2>&1-",
    "cat <&0-",
    "cat 3<&4-",
    "cat >& 1-",
    "cat >&1\\\n-",
    "cat >& -",
    'cat >&"-"',
    'cat 4<&"-"',
    'cat >&"1-"',
    'cat >&1-""',
    "cat >&+1-",
    "cat 2>&$((1))-",
    "cat 3>&$fd-",
    "cat 2>&${v}-",
    "cat <&$fd-",
    "cat 2>&$'1'-",
    "cat 2>&[1]-",
    "cat >&$target",
    'cat 1>&"$FD"',
    "cat 2>&file",
    "cat 3>&file",
    "cat <&file",
  ])(
    "rejects unmodeled descriptor operands as unsafe shell syntax: %j",
    async (source) => {
      const service = await freshRealByteService();
      await expect(
        service.loadParsedShellDocument(source),
      ).resolves.toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
      });
    },
  );

  it.each([
    "cat 2>&1",
    "cat >&2",
    'cat >&"1"',
    "cat <&0",
    "cat 1<&3",
    "cat >&file",
    "cat 1>&file",
  ])("accepts descriptor duplication and file targets: %s", async (source) => {
    const service = await freshRealByteService();
    await expect(
      service.loadParsedShellDocument(source),
    ).resolves.toMatchObject({
      ok: true,
    });
  });

  it("keeps malformed atomic-close error fragments typed raw", async () => {
    const service = await freshRealByteService();
    const descriptors = ["", "2", "{fd}"] as const;
    const operators = [">&-", "<&-"] as const;
    const fragments = ['""(', '"" )', '""`'] as const;
    for (const descriptor of descriptors) {
      for (const operator of operators) {
        for (const fragment of fragments) {
          const source = `cat ${descriptor}${operator}${fragment} extra`;
          await expect(
            service.loadParsedShellDocument(source),
          ).resolves.toMatchObject({
            ok: false,
            reason: "unsafe_shell_syntax",
            issue: "error_node",
          });
        }
      }
    }
    for (const source of [
      'cat >/tmp/output.py 2>&-""( extra <<EOF\nprint(1)\nEOF',
      'cat >/tmp/output.py 2>&-""( extra <<EOF\r\nprint(1)\r\nEOF',
    ]) {
      await expect(
        service.loadParsedShellDocument(source),
      ).resolves.toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "error_node",
      });
    }
  });

  it("rejects orphaned nonempty atomic-close continuation fragments", async () => {
    const service = await freshRealByteService();
    const descriptors = ["", "2", "{fd}"] as const;
    const operators = [">&-", "<&-"] as const;
    const lineEndings = ["\n", "\r\n"] as const;
    const fragments = ["x", '"x"', "$(printf x)"] as const;
    const sources: string[] = [];

    for (const descriptor of descriptors) {
      for (const operator of operators) {
        for (const lineEnding of lineEndings) {
          for (const fragment of fragments) {
            sources.push(
              `: ${descriptor}${operator}\\${lineEnding}${fragment}`,
              `bash -c 'echo hi' ${descriptor}${operator}\\${lineEnding}${fragment}`,
              `cat >/tmp/output.py ${descriptor}${operator}\\${lineEnding}${fragment} <<EOF${lineEnding}print(1)${lineEnding}EOF`,
            );
          }
        }
      }
    }

    for (const source of sources) {
      await expect(
        service.loadParsedShellDocument(source),
      ).resolves.toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "error_node",
      });
    }
  });

  it("rejects malformed atomic-close errors after continued empty fragments", async () => {
    const service = await freshRealByteService();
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
              await expect(
                service.loadParsedShellDocument(source),
              ).resolves.toMatchObject({
                ok: false,
                reason: "unsafe_shell_syntax",
                issue: "error_node",
              });
            }
          }
        }
      }
    }
  });

  it("rejects continued atomic closes as unsafe shell syntax", async () => {
    const service = await freshRealByteService();
    for (const source of [': >&-\\\n\\"\\"', ': <&-\\\r\n\\"\\"']) {
      await expect(
        service.loadParsedShellDocument(source),
      ).resolves.toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "error_node",
      });
    }
  });

  it("keeps nonexact brace forms out of descriptor repair", async () => {
    const service = await freshRealByteService();
    for (const source of [
      "cat {fd} >out",
      'cat "{fd}">out',
      "cat x{fd}>out",
      "cat \\{fd}>out",
      "cat {a,b}>out",
      "cat {fd}&>out",
    ]) {
      const result = await service.loadParsedShellDocument(source);
      expect(result.ok, source).toBe(true);
      if (!result.ok) continue;
      expect(result.document.commands[0]?.arguments).toHaveLength(1);
      expect(result.document.redirects[0]?.descriptor).toBeNull();
    }
  });

  it("bounds descriptor rejection to native syntax nodes", async () => {
    const service = await freshRealByteService();
    for (const source of [
      "echo '{fd}>out'",
      "printf '%s' '{fd}>out'",
      "echo ok # {fd}>out",
      "cat <<EOF\n{fd}>out\nEOF",
      "echo >out {fd}",
      "echo >out; echo {fd}",
      "echo >out\necho {fd}",
    ])
      await expect(
        service.loadParsedShellDocument(source),
      ).resolves.toMatchObject({
        ok: true,
      });

    for (const source of [
      "cat {fd}\n>one cat <<EOF\nbody\nEOF",
      "cat {fd}\r\n>one cat <<EOF\r\nbody\r\nEOF",
      "if ); then cat <<EOF\nbody\nEOF\nfi",
    ])
      await expect(
        service.loadParsedShellDocument(source),
      ).resolves.toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "error_node",
      });

    const wrapper = await service.loadParsedShellDocument(
      "bash -c 'echo {fd}>out'",
    );
    expect(wrapper).toMatchObject({ ok: true });
    await expect(
      service.loadParsedShellDocument("echo {fd}>out"),
    ).resolves.toMatchObject({
      ok: false,
      reason: "unsafe_shell_syntax",
    });
  });

  it("keeps static numeric concatenation fragments in mixed wrapper payloads", async () => {
    const service = await freshRealByteService();
    const source = [
      `/run/current-system/sw/bin/zsh -lc "cat > /tmp/cydo-heredoc-render.svg <<'EOF'`,
      '<svg xmlns="http://www.w3.org/2000/svg" width="32" height="32"><text y="20">"\'$literal</text></svg>',
      `EOF'`,
    ].join("\n");
    const result = await service.loadParsedShellDocument(source);

    expect(result.ok).toBe(true);
    if (!result.ok) return;
    const word = result.document.commands[0]?.arguments[1]?.word;
    expect(word?.kind).toBe("literal");
    if (word?.kind !== "literal") return;
    expect(word.value).toBe(
      [
        "cat > /tmp/cydo-heredoc-render.svg <<'EOF'",
        "<svg xmlns=http://www.w3.org/2000/svg width=32 height=32><text y=20>$literal</text></svg>",
        "EOF",
      ].join("\n"),
    );
    expect(
      source.slice(word.projection.span.start, word.projection.span.end),
    ).toContain('width="32"');
    const child = await loadRealDocument(service, word.value);
    const heredoc = child.redirects.find(
      (redirect) => redirect.kind === "heredoc",
    );
    expect(heredoc?.kind).toBe("heredoc");
    if (heredoc?.kind === "heredoc")
      expect(
        child.source.slice(heredoc.contentSpan.start, heredoc.contentSpan.end),
      ).toContain("<svg");
  });

  it.each([
    {
      boundary: "&" as const,
      source: 'bash -c "echo left" & bash -c "echo right"',
    },
    {
      boundary: ";;" as const,
      source: 'bash -c "echo left" ;; bash -c "echo right"',
    },
  ])("records the $boundary boundary", async ({ boundary, source }) => {
    const service = await freshRealByteService();
    const result = await service.loadParsedShellDocument(source);

    expect(result.ok).toBe(true);
    if (!result.ok) return;
    expect(result.document.commands).toHaveLength(2);
    expect(result.document.program.boundaries).toEqual([
      {
        kind: boundary === "&" ? "background" : "case",
        span: {
          start: source.indexOf(boundary),
          end: source.indexOf(boundary) + boundary.length,
        },
        text: boundary,
      },
    ]);
  });

  it.each([
    ["cat - <<EOF", [true]],
    ["tee - <<EOF", [true]],
    ["cat - > f.md <<EOF", [false]],
    ["tee >out - <<EOF", [true]],
    ["tee - >out - <<EOF", [false, true]],
  ] as const)(
    "normalizes the standalone dashes in %s",
    async (header, syntheticFlags) => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(service, header + "\nbody\nEOF");
      const spans = [...header.matchAll(/-/g)].map(({ index }) => ({
        start: index,
        end: index + 1,
      }));
      expect(document.commands[0]?.arguments).toMatchObject(
        syntheticFlags.map((synthetic, index) => ({
          synthetic,
          word: { kind: "literal", value: "-", rawSpan: spans[index] },
        })),
      );
    },
  );

  it("records arguments in a heredoc header", async () => {
    const service = await freshRealByteService();
    const source = "python3 <<EOF echo a b\nbody\nEOF";
    const result = await service.loadParsedShellDocument(source);

    expect(result.ok).toBe(true);
    if (!result.ok) return;
    const heredoc = result.document.redirects[0];
    expect(heredoc?.kind).toBe("heredoc");
    if (heredoc?.kind !== "heredoc") return;
    expect(heredoc.header.arguments.map(({ word }) => word)).toMatchObject([
      { kind: "literal", value: "echo", rawSpan: { start: 14, end: 18 } },
      { kind: "literal", value: "a", rawSpan: { start: 19, end: 20 } },
      { kind: "literal", value: "b", rawSpan: { start: 21, end: 22 } },
    ]);
  });

  it("keeps zero-length concatenation endpoints out of projections", async () => {
    const service = await freshRealByteService();
    const source = 'echo ""a""';
    const result = await service.loadParsedShellDocument(source);

    expect(result.ok).toBe(true);
    if (!result.ok) return;
    const word = result.document.commands[0]!.arguments[0]!.word;
    expect(word).toMatchObject({
      kind: "literal",
      syntax: "concatenation",
      rawSpan: { start: 5, end: 10 },
      value: "a",
    });
    if (word.kind !== "literal") return;
    expectSpan(source, word.projection.span, {
      start: 7,
      end: 8,
      text: "a",
    });
    expect(word.projection.points).toEqual([
      { child: 0, parent: 0 },
      { child: 1, parent: 1 },
    ]);
  });

  it("closes projections over trailing line continuations", async () => {
    const service = await freshRealByteService();
    const source = 'echo "a\\\n"';
    const result = await service.loadParsedShellDocument(source);

    expect(result.ok).toBe(true);
    if (!result.ok) return;
    const word = result.document.commands[0]!.arguments[0]!.word;
    expect(word).toMatchObject({
      kind: "literal",
      value: "a",
      syntax: "string",
    });
    if (word.kind !== "literal") return;
    expectSpan(source, word.projection.span, {
      start: 6,
      end: 9,
      text: "a\\\n",
    });
    expect(word.projection.points).toEqual([
      { child: 0, parent: 0 },
      { child: 1, parent: 3 },
    ]);
  });

  it("rejects a quote-only line continuation as invalid quoting", async () => {
    const service = await freshRealByteService();
    const source = 'echo "\\\n"';
    const result = await service.loadParsedShellDocument(source);

    expect(result.ok).toBe(true);
    if (!result.ok) return;
    expect(result.document.commands[0]!.arguments[0]!.word).toMatchObject({
      kind: "nonliteral",
      syntax: "string",
      rawSpan: { start: 5, end: 9 },
      reason: "invalid_quoting",
      nodeTypes: ["string"],
    });
  });

  it("publishes both pipes in a heredoc header continuation", async () => {
    const service = await freshRealByteService();
    const source = "cat <<EOF | sed x |& cat\nbody\nEOF";
    const document = await loadRealDocument(service, source);
    expect(document.program.children[0]).toMatchObject({
      kind: "pipeline",
      operators: [
        { kind: "pipe", text: "|", span: { start: 10, end: 11 } },
        { kind: "pipe_stderr", text: "|&", span: { start: 18, end: 20 } },
      ],
    });
    expect(document.commands.map(({ name }) => name)).toMatchObject([
      { value: "cat" },
      { value: "sed" },
      { value: "cat" },
    ]);
  });

  it.each([
    [
      "two writes",
      "cat > a.md <<'A'\n# a\nA\ncat > b.py <<'B'\nprint(1)\nB",
      [0, 1],
      [17, 40],
    ],
    [
      "a list then a script",
      "cd d && cat > a.md <<'A'\n# a\nA\npython3 - <<'B'\nprint(1)\nB",
      [1, 2],
      [25, 47],
    ],
  ] as const)(
    "keeps heredoc ownership and exact raw spans for %s",
    async (_label, source, owners, starts) => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(service, source);
      const heredocs = document.redirects.filter(
        (redirect) => redirect.kind === "heredoc",
      );
      expect(heredocs.map(({ ownerId }) => ownerId)).toEqual(owners);
      expect(heredocs.map(({ rawBodySpan }) => rawBodySpan)).toEqual([
        { start: starts[0], end: starts[0] + "# a\n".length },
        { start: starts[1], end: starts[1] + "print(1)\n".length },
      ]);
      expect(
        heredocs.map(({ rawBodySpan: { start, end } }) =>
          source.slice(start, end),
        ),
      ).toEqual(["# a\n", "print(1)\n"]);
    },
  );

  it.each([
    ["an earlier body", "  first\n", "second\n"],
    ["the last body", "first\n", "\tsecond\n"],
  ])(
    "preserves indentation in %s of sequential heredocs",
    async (_label, first, second) => {
      const source = "cat <<A\n" + first + "A\ncat <<B\n" + second + "B";
      const service = await freshRealByteService();
      const document = await loadRealDocument(service, source);
      const heredocs = document.redirects.filter(
        (redirect) => redirect.kind === "heredoc",
      );
      expect(heredocs).toHaveLength(2);
      for (const [index, body] of [first, second].entries()) {
        const { rawBodySpan, contentSpan } = heredocs[index]!;
        const start = source.indexOf(body);
        expectSpan(source, rawBodySpan, {
          start,
          end: start + body.length,
          text: body,
        });
        expectSpan(source, contentSpan, {
          start,
          end: start + body.length - 1,
          text: body.slice(0, -1),
        });
      }
    },
  );

  it.each([
    ["python3 - <<A <<B\nfirst\nA\nsecond\nB\n", { start: 14, end: 17 }],
    [
      "cat <<A > f1; cat <<B > f2\nfirst\nA\nsecond\nB\n",
      { start: 4, end: 12 },
    ],
    ["cat <<A > f1; \\\ncat <<B > f2\nx\nA\ny\nB", { start: 4, end: 12 }],
    [
      "cat <<A > f1; \\\r\ncat <<B > f2\r\nx\r\nA\r\ny\r\nB",
      { start: 4, end: 12 },
    ],
    ["cat <<A > 'f\n1'; cat <<B > f2\nx\nA\ny\nB", { start: 4, end: 15 }],
    ["cat <<A <<B && ((1\n+ 2))\nx\nA\ny\nB", { start: 8, end: 11 }],
    [
      "cat <<A > f1; ((1\n+2)) && cat <<B > f2\nx\nA\ny\nB",
      { start: 4, end: 12 },
    ],
  ])("rejects a proven same-line heredoc shape %j", async (source, span) => {
    const service = await freshRealByteService();
    await expect(service.loadParsedShellDocument(source)).resolves.toEqual({
      ok: false,
      reason: "invalid_heredoc",
      issue: "same_line",
      span,
    });
  });

  it.each([
    [
      "cat <<A > f1; # c \\\ncat <<B > f2\nx\nA\ny\nB",
      "invalid_heredoc",
      "incomplete",
      4,
      12,
    ],
    [
      "cat <<A > f1;\ncat <<B > f2\nx\nA\ny\nB",
      "unsafe_shell_syntax",
      "error_node",
      12,
      13,
    ],
  ])(
    "retains the rejection across a real line break in %j",
    async (source, reason, issue, start, end) => {
      const service = await freshRealByteService();
      await expect(service.loadParsedShellDocument(source)).resolves.toEqual({
        ok: false,
        reason,
        issue,
        span: { start, end },
        completePrefix: null,
      });
    },
  );

  it.each([
    ["cat <<\nA <<B\nx\nA\ny\nB", { start: 6, end: 7 }],
    ["cat <<A > f1; cat <<\nB > f2\nx\nA\ny\nB", { start: 20, end: 21 }],
    ["cat <<A > f1; cat <<B >\nf2\nx\nA\ny\nB", { start: 23, end: 24 }],
    [">\nf cat <<A <<B\nx\nA\ny\nB", { start: 1, end: 2 }],
    ["2>out \\\n\nX=1 Y=2 cat <<A <<B\nx\nA\ny\nB", { start: 8, end: 9 }],
    [
      "2>out \\\n\nX=1 Y=2 cat <<A > f1; cat <<B > f2\nx\nA\ny\nB",
      { start: 8, end: 9 },
    ],
    ["cat <<A > f1; >\nx cat <<B > f2\nx\nA\ny\nB", { start: 15, end: 16 }],
    [
      "cat <<A > f1; X=(a\nb) && cat <<B > f2\nx\nA\ny\nB",
      { start: 18, end: 19 },
    ],
    ["cat <<A <<B && X=(a\nb)\nx\nA\ny\nB", { start: 19, end: 20 }],
    ["cat <<A | x=(a\nb)\nx\nA\ncat <<B\ny\nB", { start: 14, end: 15 }],
  ])(
    "reports a folded header before choosing same_line in %j",
    async (source, span) => {
      const service = await freshRealByteService();
      await expect(service.loadParsedShellDocument(source)).resolves.toEqual({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "word_boundary",
        span,
      });
    },
  );

  it("keeps sequential heredocs inside opaque controls unpublished", async () => {
    const service = await freshRealByteService();
    const source = "if true; then cat <<A\na\nA\ncat <<B\nb\nB\nfi";
    const document = await loadRealDocument(service, source);
    expect(document.redirects).toEqual([]);
    expect(document.program.children).toEqual([
      {
        kind: "opaque",
        nodeType: "if_statement",
        reason: "control_body",
        span: { start: 0, end: source.length },
      },
    ]);
  });

  it("inventories invalid heredocs inside opaque controls", async () => {
    const service = await freshRealByteService();
    const invalidSource = "if true; then cat <<-A\na\nA\nfi";
    const invalid = await service.loadParsedShellDocument(invalidSource);
    expect(invalid).toEqual({
      ok: false,
      reason: "invalid_heredoc",
      issue: "indented",
      span: {
        start: invalidSource.indexOf("<<-"),
        end: invalidSource.indexOf("<<-") + 3,
      },
    });

    const unsupportedSource = "if true; then cat <<$A\nbody\n$A\nfi";
    const unsupported =
      await service.loadParsedShellDocument(unsupportedSource);
    expect(unsupported).toMatchObject({
      ok: false,
      reason: "invalid_heredoc",
      issue: "unsupported_delimiter",
    });
    if (!unsupported.ok && unsupported.reason === "invalid_heredoc")
      expectSpan(unsupportedSource, unsupported.span, {
        start: unsupportedSource.indexOf("$A"),
        end: unsupportedSource.indexOf("$A") + 2,
        text: "$A",
      });

    const incompleteSource = "if true; then cat <<A\nbody";
    const incomplete = await service.loadParsedShellDocument(incompleteSource);
    expect(incomplete).toMatchObject({
      ok: false,
      reason: "invalid_heredoc",
      issue: "incomplete",
    });

    const malformedIncompleteSource = "if ); then cat <<EOF\nbody";
    await expect(
      service.loadParsedShellDocument(malformedIncompleteSource),
    ).resolves.toMatchObject({
      ok: false,
      reason: "unsafe_shell_syntax",
      issue: "error_node",
    });
  });

  it.each([
    ["<&", "error_node"],
    [">&", "error_node"],
    ["<>", "error_node"],
    ["<<<", "missing_node"],
    ["<", "missing_node"],
    [">", "missing_node"],
    [">>", "missing_node"],
    ["&>", "missing_node"],
    ["&>>", "missing_node"],
    [">|", "missing_node"],
  ])("reports an unterminated operand after %s", async (operator, issue) => {
    const service = await freshRealByteService();
    const prefix = "cat > a.md <<'A'\n# a\nA\n";
    for (const suffix of ["", "\necho ok"]) {
      await expect(
        service.loadParsedShellDocument(prefix + `cat ${operator}"` + suffix),
      ).resolves.toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue,
        completePrefix: { source: prefix },
      });
    }
  });

  it("reports an incomplete trailing heredoc after a complete one", async () => {
    const service = await freshRealByteService();
    const source = "cat > a.md <<'A'\n# a\nA\ncat > b.md <<'B'\n# partial";

    await expect(
      service.loadParsedShellDocument(source),
    ).resolves.toMatchObject({
      ok: false,
      reason: "invalid_heredoc",
      issue: "incomplete",
      span: { start: 34, end: 49 },
      completePrefix: { source: "cat > a.md <<'A'\n# a\nA\n" },
    });
  });

  it("reports an incomplete heredoc with only a comment in its body", async () => {
    const service = await freshRealByteService();
    const source = "cat > b.md <<'B'\n# partial";

    await expect(
      service.loadParsedShellDocument(source),
    ).resolves.toMatchObject({
      ok: false,
      reason: "invalid_heredoc",
      issue: "incomplete",
    });
  });

  it.each([
    {
      position: "at the start",
      index: 0,
      command: "cat <<'EOF'",
      separator: ";",
    },
    {
      position: "in the middle",
      index: 2_000,
      command: "cat <<'EOF'",
      separator: ";",
    },
    {
      position: "before a background separator",
      index: 0,
      command: "cat >顔.md <<'EOF'",
      separator: "&",
    },
  ])(
    "reports an incomplete heredoc $position of a long list",
    async ({ index, command, separator }) => {
      // Each position uses a generated 4,000-command list to stress recovery.
      const service = await freshRealByteService(false);
      const parts = Array.from({ length: 4_000 }, () => "true");
      parts[index] = command;
      const source = parts.join(`${separator} `) + "\nx\nEOF\n";
      const heredocStart = source.indexOf("<<");
      const expected = {
        ok: false,
        reason: "invalid_heredoc",
        issue: "incomplete",
        span: { start: heredocStart, end: heredocStart + "<<'EOF'".length },
        completePrefix:
          index === 0
            ? null
            : { source: parts.slice(0, index).join("; ") + ";" },
      };

      expect(await service.loadParsedShellDocument(source)).toMatchObject(
        expected,
      );
    },
  );

  it("retains pipeline and list operators in source order", async () => {
    const service = await freshRealByteService();
    const source = "echo x |& cat\necho a || echo b";
    const document = await loadRealDocument(service, source);
    expect(document.program.children).toMatchObject([
      {
        kind: "pipeline",
        operators: [
          { kind: "pipe_stderr", text: "|&", span: { start: 7, end: 9 } },
        ],
      },
      {
        kind: "list",
        operators: [{ kind: "or", text: "||", span: { start: 21, end: 23 } }],
      },
    ]);
  });

  it("represents a redirection-only statement as an opaque unit", async () => {
    const service = await freshRealByteService();
    for (const source of [">out", ">out & 2>&1"]) {
      const result = await service.loadParsedShellDocument(source);

      expect(result.ok).toBe(true);
      if (!result.ok) continue;
      expect(result.document.program.children).toEqual(
        source === ">out"
          ? [
              {
                kind: "opaque",
                span: { start: 0, end: source.length },
                nodeType: "redirected_statement",
                reason: "unsupported_construct",
              },
            ]
          : [
              {
                kind: "opaque",
                span: { start: 0, end: 4 },
                nodeType: "redirected_statement",
                reason: "unsupported_construct",
              },
              {
                kind: "opaque",
                span: { start: 7, end: source.length },
                nodeType: "redirected_statement",
                reason: "unsupported_construct",
              },
            ],
      );
      expect(result.document.commands).toEqual([]);
      expect(result.document.redirects).toEqual([]);
      expect(result.document.program.boundaries).toEqual(
        source === ">out"
          ? []
          : [{ kind: "background", text: "&", span: { start: 5, end: 6 } }],
      );
    }
  });

  it("rejects an ownerless complete heredoc", async () => {
    const service = await freshRealByteService();
    await expect(
      service.loadParsedShellDocument("<<EOF\nbody\nEOF"),
    ).resolves.toMatchObject({
      ok: false,
      reason: "unsafe_shell_syntax",
      issue: "error_node",
    });
  });

  it("keeps nested heredoc and invalid-looking text opaque in a heredoc body", async () => {
    const service = await freshRealByteService();
    for (const source of [
      "cat <<OUT\n$(cat <<IN\nx\nIN\n)\nOUT",
      "cat <<EOF\n$(echo &&)\nEOF",
    ]) {
      const result = await service.loadParsedShellDocument(source);

      expect(result.ok).toBe(true);
      if (!result.ok) continue;
      expect(result.document.commands).toHaveLength(1);
      expect(result.document.redirects).toHaveLength(1);

      const redirect = result.document.redirects[0];
      expect(redirect?.kind).toBe("heredoc");
    }
  });

  it.each([
    {
      label: "if body",
      source: ["if true; then cat <<EOF", "body", "EOF", "fi"].join("\n"),
      nodeType: "if_statement",
    },
    {
      label: "function body",
      source: ["run() { cat <<EOF", "body", "EOF", "}"].join("\n"),
      nodeType: "function_definition",
    },
    {
      label: "command-substitution body",
      source: ["echo $(cat <<EOF", "body", "EOF", ")"].join("\n"),
      nodeType: "command",
    },
  ])(
    "validates a single heredoc in an opaque $label without publishing its inner data",
    async ({ source, nodeType }) => {
      const service = await freshRealByteService();
      const result = await service.loadParsedShellDocument(source);

      expect(result.ok).toBe(true);
      if (!result.ok) return;
      expect(result.document.redirects).toEqual([]);

      if (nodeType === "command") {
        expect(result.document.commands).toHaveLength(1);
        expect(result.document.commands[0]?.name).toMatchObject({
          kind: "literal",
          value: "echo",
        });
        expect(result.document.program.children).toHaveLength(1);
        expect(result.document.program.children[0]?.kind).toBe("command");
        return;
      }

      expect(result.document.commands).toEqual([]);
      expect(result.document.program.children).toEqual([
        {
          kind: "opaque",
          span: { start: 0, end: source.length },
          nodeType,
          reason: "control_body",
        },
      ]);
    },
  );

  it.each(["<<EOF\nbody\nEOF", "2<<EOF\nbody\nEOF", "<<EOF >out\nbody\nEOF"])(
    "rejects complete ownerless heredoc %s",
    async (source) => {
      const service = await freshRealByteService();
      await expect(
        service.loadParsedShellDocument(source),
      ).resolves.toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "error_node",
      });
    },
  );

  it("keeps adjacent literal-zero descriptors typed raw with tree-sitter-bash 0.25.1", async () => {
    const service = await freshRealByteService();
    const source = "cat 0<in";
    const result = await service.loadParsedShellDocument(source);

    expect(result).toMatchObject({
      ok: false,
      reason: "unsafe_shell_syntax",
      issue: "error_node",
      span: { start: 4, end: 5 },
    });
  });

  it("pins adjacent fd-zero and leading-zero grammar limits to typed raw", async () => {
    const service = await freshRealByteService();
    for (const source of [
      "cat 0>out",
      "cat 0>&1",
      "cat 0<&1",
      "python3 <<EOF 0<&0\nprint(1)\nEOF",
      "cat 0<<EOF\nbody\nEOF",
      "cat 01>out",
      "cat 02>out",
      "cat 01<<EOF\nbody\nEOF",
      "cat 02<<EOF\nbody\nEOF",
      "cat >a 0>/tmp/output.py <<EOF\nprint(1)\nEOF",
      "cat >a 0>&1",
      "cat >a 0<&1",
      "cat >a 01>/tmp/output.py",
      "cat >a 0>/tmp/output.py 1>&2",
    ]) {
      const result = await service.loadParsedShellDocument(source);
      expect(result, source).toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "error_node",
      });
    }
  });

  it("rejects adjacent numeric descriptors across line continuations", async () => {
    const service = await freshRealByteService();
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
      const result = await service.loadParsedShellDocument(source);
      expect(result, source).toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "error_node",
      });
    }
  });

  it("keeps a whitespace boundary before a continuation numeric argument", async () => {
    const service = await freshRealByteService();
    for (const source of ["cat >a 0 \\\n>out", "cat >a 0 \\\r\n>out"]) {
      const result = await service.loadParsedShellDocument(source);
      expect(result.ok, source).toBe(true);
      if (!result.ok) continue;
      expect(result.document.source).toBe(source);
      expect(result.document.commands[0]?.arguments).toHaveLength(1);
      expect(
        result.document.commands[0]?.arguments[0]?.word.rawSpan.start,
      ).toBe(source.indexOf("0"));
      expect(result.document.redirects).toHaveLength(2);
      expect(result.document.redirects[1]?.descriptor).toBeNull();
    }
  });

  it("keeps whitespace-separated numeric controls as ordinary argv", async () => {
    const service = await freshRealByteService();
    for (const source of ["cat 0 >out", "cat 01 >out", "echo 0 01 02"]) {
      const result = await service.loadParsedShellDocument(source);
      expect(result.ok, source).toBe(true);
      if (!result.ok) continue;
      expect(result.document.commands[0]?.arguments.length, source).toBe(
        source.startsWith("echo") ? 3 : 1,
      );
      if (!source.startsWith("echo"))
        expect(result.document.redirects[0]?.descriptor, source).toBeNull();
    }
  });

  it("assigns swallowed redirect words to their AST owners", async () => {
    const service = await freshRealByteService();
    const wrapper = await service.loadParsedShellDocument(
      "bash -c 'cat README.md' >out unexpected",
    );
    expect(wrapper.ok).toBe(true);
    if (!wrapper.ok) return;
    expect(
      wrapper.document.commands[0]?.arguments.map((argument) =>
        argument.word.kind === "literal" ? argument.word.value : null,
      ),
    ).toEqual(["-c", "cat README.md", "unexpected"]);
    expect(wrapper.document.redirects[0]).toMatchObject({
      span: { start: 24, end: 28 },
      destination: { kind: "literal", value: "out" },
    });
    const destination = await service.loadParsedShellDocument('cat >out"put"');
    expect(destination.ok).toBe(true);
    if (!destination.ok) return;
    expect(destination.document.redirects[0]).toMatchObject({
      span: { start: 4, end: 13 },
      destination: {
        kind: "literal",
        value: "output",
        rawSpan: { start: 5, end: 13 },
      },
    });

    const separated = await service.loadParsedShellDocument(
      "cat >out unexpected",
    );
    expect(separated.ok).toBe(true);
    if (!separated.ok) return;
    expect(separated.document.commands[0]?.arguments).toHaveLength(1);
    expect(separated.document.commands[0]?.arguments[0]?.word).toMatchObject({
      kind: "literal",
      value: "unexpected",
      rawSpan: { start: 9, end: 19 },
    });
    expect(separated.document.redirects[0]?.span).toEqual({
      start: 4,
      end: 8,
    });
  });

  it("joins only backslash line continuations in redirect destinations", async () => {
    const service = await freshRealByteService();
    for (const [source, value, rawEnd] of [
      ["cat >out\\\nput", "output", 13],
      ["cat >out\\\r\nput", "output", 14],
    ] as const) {
      const result = await service.loadParsedShellDocument(source);
      expect(result.ok).toBe(true);
      if (!result.ok) continue;
      expect(result.document.redirects[0]).toMatchObject({
        span: { start: 4, end: rawEnd },
        destination: {
          kind: "literal",
          value,
          rawSpan: { start: 5, end: rawEnd },
        },
      });
      expect(result.document.commands[0]?.arguments).toEqual([]);
    }
    const separated = await service.loadParsedShellDocument("cat >out\\\n put");
    expect(separated.ok).toBe(true);
    if (!separated.ok) return;
    expect(separated.document.commands[0]?.arguments[0]?.word).toMatchObject({
      kind: "literal",
      value: "put",
      rawSpan: { start: 11, end: 14 },
    });
    expect(separated.document.redirects[0]?.span).toEqual({
      start: 4,
      end: 8,
    });
  });

  it("keeps exclusive sibling redirect spans and ordered suffix argv", async () => {
    const service = await freshRealByteService();
    const source = "cat x >a y >b z";
    const result = await service.loadParsedShellDocument(source);
    expect(result.ok).toBe(true);
    if (!result.ok) return;
    expect(
      result.document.commands[0]?.arguments.map(
        (argument) => argument.word.rawSpan,
      ),
    ).toEqual([
      { start: 4, end: 5 },
      { start: 9, end: 10 },
      { start: 14, end: 15 },
    ]);
    expect(result.document.redirects.map((redirect) => redirect.span)).toEqual([
      { start: 6, end: 8 },
      { start: 11, end: 13 },
    ]);
  });

  it("rejects variable descriptor ownership repairs", async () => {
    const service = await freshRealByteService();
    for (const source of [
      "{fd}>out echo hi",
      "{a}>out {b}>out2 echo hi",
      "cat >a {fd}>b",
    ]) {
      await expect(
        service.loadParsedShellDocument(source),
      ).resolves.toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "error_node",
      });
    }
  });

  it("rejects continued variable descriptors", async () => {
    const service = await freshRealByteService();
    for (const source of [
      "cat {fd}\\\n>out",
      "cat {fd}\\\r\n>out",
      "{fd}\\\n>out echo hi",
      "{fd}\\\r\n>out echo hi",
    ]) {
      await expect(
        service.loadParsedShellDocument(source),
      ).resolves.toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "error_node",
      });
    }
  });

  it("rejects recovered prefix syntax", async () => {
    const service = await freshRealByteService();
    for (const source of [
      "{fd}\\\n>one echo >two bash -c 'echo hi'",
      "{fd}\\\r\n>&- echo hi",
    ]) {
      await expect(
        service.loadParsedShellDocument(source),
      ).resolves.toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "error_node",
      });
    }
  });

  it("keeps unaccounted anonymous recovered-prefix children typed raw", async () => {
    const service = await freshRealByteService();
    for (const source of [
      "{fd}\\\n>one bash -c 'echo hi' )",
      "{fd}\\\r\n>one bash -c 'echo hi' )",
      "{fd}\\\n>one echo >two )",
      "{fd}\\\r\n>one echo >two )",
      "{fd}\\\n>one echo >two $(",
      "{fd}\\\r\n>one echo >two $(",
    ]) {
      await expect(
        service.loadParsedShellDocument(source),
      ).resolves.toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "error_node",
      });
    }
  });

  it("retains nested redirect suffix words in heredoc headers", async () => {
    const service = await freshRealByteService();
    const source = "cat <<EOF >out echo hi\nbody\nEOF";
    const result = await service.loadParsedShellDocument(source);
    expect(result.ok).toBe(true);
    if (!result.ok) return;
    const heredoc = result.document.redirects.find(
      (redirect) => redirect.kind === "heredoc",
    );
    expect(heredoc?.kind).toBe("heredoc");
    if (heredoc?.kind !== "heredoc") return;
    expect(
      heredoc.header.arguments.map((argument) =>
        argument.word.kind === "literal" ? argument.word.value : null,
      ),
    ).toEqual(["echo", "hi"]);
    expect(heredoc.headerSpan).toEqual({ start: 0, end: 22 });
    expect(heredoc.headerLineBreakSpan).toEqual({ start: 22, end: 23 });
  });

  it.each([
    [
      "X=1",
      [
        {
          span: { start: 0, end: 3 },
          name: "X",
          nameSpan: { start: 0, end: 1 },
          value: { kind: "literal", value: "1", rawSpan: { start: 2, end: 3 } },
        },
      ],
    ],
    [
      "X=1 Y=2",
      [
        {
          span: { start: 0, end: 3 },
          name: "X",
          nameSpan: { start: 0, end: 1 },
          value: { kind: "literal", value: "1", rawSpan: { start: 2, end: 3 } },
        },
        {
          span: { start: 4, end: 7 },
          name: "Y",
          nameSpan: { start: 4, end: 5 },
          value: { kind: "literal", value: "2", rawSpan: { start: 6, end: 7 } },
        },
      ],
    ],
    [
      "X=$(pwd)",
      [
        {
          span: { start: 0, end: 8 },
          name: "X",
          nameSpan: { start: 0, end: 1 },
          value: { kind: "nonliteral", rawSpan: { start: 2, end: 8 } },
        },
      ],
    ],
  ] as const)(
    "normalizes standalone assignments in %s",
    async (source, assignments) => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(service, source);

      expect(document.program.children).toMatchObject([
        {
          kind: "assignments",
          span: { start: 0, end: source.length },
          assignments,
        },
      ]);
      expect(document.commands).toEqual([]);
      expect(document.redirects).toEqual([]);
    },
  );

  it.each([
    ["X+=x", "+="],
    ["X+=", "+="],
    ["X=x", "="],
  ] as const)(
    "publishes the same operator for standalone and prefix %s",
    async (source, operator) => {
      const service = await freshRealByteService();
      const standalone = await loadRealDocument(service, source);
      const [unit] = standalone.program.children;
      if (unit?.kind !== "assignments")
        throw new Error("expected an assignment unit");
      expect(unit.assignments.map((assignment) => assignment.operator)).toEqual(
        [operator],
      );
      const prefix = await loadRealDocument(service, source + " cat f");
      expect(
        prefix.commands[0]?.assignments.map(
          (assignment) => assignment.operator,
        ),
      ).toEqual([operator]);
    },
  );

  it.each([
    ["X[$(pwd)]=1", "X[$(pwd)]", "nonliteral", "literal"],
    ["X[0]=1", "X[0]", "nonliteral", "literal"],
    ["X=a:~", "X", "identifier", "nonliteral"],
    ["X='a':~", "X", "identifier", "nonliteral"],
    ["X=a:'~'", "X", "identifier", "literal"],
  ] as const)(
    "normalizes assignment expansion in %s",
    async (source, name, nameKind, valueKind) => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(service, source);
      const [unit] = document.program.children;
      if (unit?.kind !== "assignments")
        throw new Error("expected an assignment unit");
      expect(unit.assignments).toHaveLength(1);
      const [assignment] = unit.assignments;
      expect(assignment?.name).toBe(name);
      expect(assignment?.nameKind).toBe(nameKind);
      expect(assignment?.value?.kind).toBe(valueKind);
    },
  );

  const command = { kind: "command" };
  const opaque = { kind: "opaque" };
  const redirectedCommand = { kind: "redirected_statement", body: command };
  const threeStagePipeline = {
    kind: "pipeline",
    children: [command, command, command],
  };
  const assignments = (...names: string[]) => ({
    kind: "assignments",
    assignments: names.map((name) => ({ name })),
  });
  const newline = (start: number, text: "\n" | "\r\n" = "\n") => ({
    kind: "newline",
    text,
    span: { start, end: start + text.length },
  });

  it.each([
    [
      "a|b|c\nd>e",
      [threeStagePipeline, redirectedCommand],
      [newline(5)],
      [[], [], [], []],
    ],
    [
      "a|b|c\r\nd>e",
      [threeStagePipeline, redirectedCommand],
      [newline(5, "\r\n")],
      [[], [], [], []],
    ],
    [
      "a|b|c\nd && e",
      [threeStagePipeline, { kind: "list", children: [command, command] }],
      [newline(5)],
      [[], [], [], [], []],
    ],
    [
      "a|b|c\nd e\nf>g",
      [threeStagePipeline, command, redirectedCommand],
      [newline(5), newline(9)],
      [[], [], [], [], []],
    ],
    [
      "a|b|c\n$S/x > o",
      [threeStagePipeline, redirectedCommand],
      [newline(5)],
      [[], [], [], []],
    ],
    [
      'a|b|c\n"$x" >f',
      [threeStagePipeline, redirectedCommand],
      [newline(5)],
      [[], [], [], []],
    ],
    [
      "a|b|c\n(d)>e",
      [threeStagePipeline, { kind: "redirected_statement", body: opaque }],
      [newline(5)],
      [[], [], []],
    ],
    [
      "a|b|c\nX=1",
      [threeStagePipeline, assignments("X")],
      [newline(5)],
      [[], [], []],
    ],
    [
      "a|b|c\n\nd>e",
      [threeStagePipeline, redirectedCommand],
      [newline(5)],
      [[], [], [], []],
    ],
    [
      "a|b|c\n# k\nd>e",
      [threeStagePipeline, redirectedCommand],
      [newline(5)],
      [[], [], [], []],
    ],
    ["X=1 Y=2\ncat f", [assignments("X", "Y"), command], [newline(7)], [[]]],
    [
      "X=1 Y=2\nZ=3 cat f",
      [assignments("X", "Y"), command],
      [newline(7)],
      [["Z"]],
    ],
    ["X=1 Y=\ncat f", [assignments("X", "Y"), command], [newline(6)], [[]]],
    [
      "X=1 Y=2\n>out cat f",
      [assignments("X", "Y"), command],
      [newline(7)],
      [[]],
    ],
    [
      "X=1 Y=2\r\ncat f",
      [assignments("X", "Y"), command],
      [newline(7, "\r\n")],
      [[]],
    ],
    [
      "X=1 Y=2 >out\ncat f",
      [{ kind: "redirected_statement", body: assignments("X", "Y") }, command],
      [newline(12)],
      [[]],
    ],
    ["X=1 \\\n\nY=2 cat", [assignments("X"), command], [newline(6)], [["Y"]]],
    ["2>out \\\n\n3>x cat", [opaque, command], [newline(8)], [[]]],
    ["cat >f \\\n\n2>g", [redirectedCommand, opaque], [newline(9)], [[]]],
    [
      "X=1 Y=$(printf x)\ncat > a.md <<A\nx\nA",
      [assignments("X", "Y"), redirectedCommand],
      [newline(17)],
      [[]],
    ],
    [
      "2>out \\\n\nX=1 Y=2 cat > a.md <<A\nx\nA",
      [opaque, redirectedCommand],
      [newline(8)],
      [["X", "Y"]],
    ],
    [
      "X=1 \\\n\nY=2; cat > a.md <<A\nx\nA",
      [assignments("X"), assignments("Y"), redirectedCommand],
      [
        newline(6),
        { kind: "semicolon", text: ";", span: { start: 10, end: 11 } },
      ],
      [[]],
    ],
  ] as const)(
    "normalises a native line fold in %j",
    async (source, units, boundaries, prefixes) => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(service, source);
      expect(document.source).toBe(source);
      expect(document.program.children).toMatchObject(units);
      expect(document.program.boundaries).toEqual(boundaries);
      expect(
        document.commands.map(({ assignments }) =>
          assignments.map(({ name }) => name),
        ),
      ).toEqual(prefixes);
      service.assertValidParsedShellDocument(document);
    },
  );

  it.each([1, 10, 16])(
    "re-parses %i independent folds within the round limit",
    async (count) => {
      const { service, treeSitter, assetRuntime } = await freshShellParser();
      assetRuntime.configureTreeSitterAssets(installedTreeSitterBytes);
      const source = "a|b|c\nd>e\n".repeat(count);
      const forced = "a|b|c;d>e\n".repeat(count);
      const parse = vi.spyOn(treeSitter.Parser.prototype, "parse");
      const recovered = await loadRealDocument(service, source)
        .then((document) => {
          expect(parse).toHaveBeenCalledTimes(count + 1);
          return document;
        })
        .finally(() => {
          parse.mockRestore();
        });

      const fresh = await loadRealDocument(service, forced);
      expect(recovered.program.boundaries).toHaveLength(2 * count - 1);
      expect(recovered).toEqual({
        ...fresh,
        source,
        program: {
          ...fresh.program,
          boundaries: fresh.program.boundaries.map((boundary) =>
            boundary.kind === "semicolon"
              ? newline(boundary.span.start)
              : boundary,
          ),
        },
      });
      service.assertValidParsedShellDocument(recovered);
    },
  );

  it.each([
    ["17 pipeline folds", "a|b|c\nd>e\n".repeat(17), 5, true],
    // The 200-fold rows are not swept. Each prefix runs every re-parse
    // round, so sweeping them takes minutes. The 17-fold rows sweep the
    // same capped state.
    ["200 pipeline folds", "a|b|c\nd>e\n".repeat(200), 5, false],
    [
      "17 stacked assignment folds",
      "A=0 B=0\n" + "A=1 B=2 >f\n".repeat(17) + "z>g",
      7,
      true,
    ],
    [
      "200 stacked assignment folds",
      "A=0 B=0\n" + "A=1 B=2 >f\n".repeat(200) + "z>g",
      7,
      false,
    ],
  ])(
    "keeps the base rejection beyond the round limit for %s",
    async (_, source, start, capture) => {
      const { service, treeSitter, assetRuntime } =
        await freshShellParser(capture);
      assetRuntime.configureTreeSitterAssets(installedTreeSitterBytes);
      const parse = vi.spyOn(treeSitter.Parser.prototype, "parse");
      try {
        await expect(service.loadParsedShellDocument(source)).resolves.toEqual({
          ok: false,
          reason: "unsafe_shell_syntax",
          issue: "word_boundary",
          span: { start, end: start + 1 },
        });
        expect(parse).toHaveBeenCalledTimes(17);
      } finally {
        parse.mockRestore();
      }
    },
  );

  it.each([
    ["{ a|b|c\nd>e; }", ["a", "b", "c", "d"]],
    ["if t; then a|b|c\nd>e; fi", ["t", "a", "b", "c", "d"]],
    ["x=$(a|b|c\nd>e)", ["a", "b", "c", "d"]],
  ] as const)(
    "normalises a native line fold inside %j",
    async (source, names) => {
      const { service, treeSitter, assetRuntime } = await freshShellParser();
      assetRuntime.configureTreeSitterAssets(installedTreeSitterBytes);
      // The pass-through spy calls the method with the original receiver.
      // eslint-disable-next-line @typescript-eslint/unbound-method
      const parse = treeSitter.Parser.prototype.parse;
      const sequences: {
        name: string | undefined;
        args: string[];
        redirected: boolean;
      }[][] = [];
      const parseSpy = vi
        .spyOn(treeSitter.Parser.prototype, "parse")
        .mockImplementation(function (this: TreeSitterTypes.Parser, ...args) {
          const tree = parse.apply(this, args);
          sequences.push(
            tree!.rootNode.descendantsOfType("command").map((node) => ({
              name: node.childForFieldName("name")?.text,
              args: node
                .childrenForFieldName("argument")
                .map(({ text }) => text),
              redirected: node.parent?.type === "redirected_statement",
            })),
          );
          return tree;
        });
      const document = await loadRealDocument(service, source).finally(() => {
        parseSpy.mockRestore();
      });
      expect(document.source).toBe(source);
      expect(document.program.children).toMatchObject([
        source.startsWith("x=")
          ? assignments("x")
          : {
              kind: "opaque",
              reason: "control_body",
            },
      ]);
      expect(document.program.boundaries).toEqual([]);
      expect(sequences[1]).toEqual(
        names.map((name) => ({ name, args: [], redirected: name === "d" })),
      );
      service.assertValidParsedShellDocument(document);
    },
  );

  it("preserves the file and heredoc redirects after a native line fold", async () => {
    const service = await freshRealByteService();
    const document = await loadRealDocument(
      service,
      "a|b|c\ncat > f.md <<A\nx\nA",
    );
    expect(document.program.children).toMatchObject([
      threeStagePipeline,
      redirectedCommand,
    ]);
    expect(document.program.boundaries).toEqual([newline(5)]);
    expect(document.redirects.map(({ kind }) => kind)).toEqual([
      "file",
      "heredoc",
    ]);
    service.assertValidParsedShellDocument(document);
  });

  it("does not recover a prefix by forcing a newline in an incomplete tree", async () => {
    const service = await freshRealByteService();
    await expect(
      service.loadParsedShellDocument("a|b|c\nd>e\ncat <<A"),
    ).resolves.toEqual({
      ok: false,
      reason: "invalid_heredoc",
      issue: "incomplete",
      span: { start: 14, end: 17 },
      completePrefix: null,
    });
  });

  it("keeps the unfolded prefix of an incomplete tree", async () => {
    const service = await freshRealByteService();
    await expect(
      service.loadParsedShellDocument("a|b\nd>e\ncat <<A"),
    ).resolves.toMatchObject({
      ok: false,
      reason: "invalid_heredoc",
      issue: "incomplete",
      span: { start: 12, end: 15 },
      completePrefix: {
        program: {
          children: [
            { kind: "pipeline", children: [command, command] },
            redirectedCommand,
          ],
          boundaries: [newline(3)],
        },
      },
    });
  });

  it.each([
    "a|b|c\nd>f\nwhile t; do e; done <<A\nx\nA",
    "a|b|c;d>f\nwhile t; do e; done <<A\nx\nA",
  ])("rejects a heredoc on a while loop in %j", async (source) => {
    const service = await freshRealByteService();
    await expect(
      service.loadParsedShellDocument(source),
    ).resolves.toMatchObject({
      ok: false,
      reason: "invalid_heredoc",
      issue: "missing_owner",
      span: { start: 30, end: 37 },
    });
  });

  it("rejects an apparent fold in a pending heredoc body", async () => {
    const service = await freshRealByteService();
    await expect(
      service.loadParsedShellDocument("cat <<E; a|b|c\nd>e\nbody\nE"),
    ).resolves.toMatchObject({ ok: false });
  });

  it.each([
    ["X=1 >out Y=2\ncat f", "\n"],
    ["X=1 Y=2 >\nout cat f", "\n"],
    ["X=1 Y=2 <<<\nz cat f", "\n"],
    ["X=1 >out\nY=2 cat f", "\n"],
    ["X=1 Y=2 # comment\\\ncat f", "\n"],
    ["X=1 Y=2 # comment\r\ncat f", "\r\n"],
  ])(
    "rejects an unrecoverable folded command prefix in %j",
    async (source, lineBreak) => {
      const service = await freshRealByteService();
      const start = source.indexOf(lineBreak);
      await expect(service.loadParsedShellDocument(source)).resolves.toEqual({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "word_boundary",
        span: { start, end: start + lineBreak.length },
      });
    },
  );

  it.each([
    ["X=1\ncat f", ["assignments", "command"], [[]]],
    ["X=1\nY=2 cat f", ["assignments", "command"], [["Y"]]],
    ["X=1 Y=2\nZ=3", ["assignments", "assignments"], []],
    ["X=1 Y=2\n>out", ["assignments", "opaque"], []],
    ["X=1 \\\ncat f", ["command"], [["X"]]],
    ["X=1 Y=2 \\\r\ncat f", ["command"], [["X", "Y"]]],
    ["X='one\ntwo' Y=2 cat f", ["command"], [["X", "Y"]]],
    ["X=1 Y=2 >'x\ny' cat f", ["command"], [["X", "Y"]]],
    ["X=$(printf x\n) Y=2 cat f", ["command"], [["X", "Y"]]],
  ] as const)(
    "preserves real assignment and command boundaries in %j",
    async (source, kinds, prefixes) => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(service, source);
      expect(document.program.children.map(({ kind }) => kind)).toEqual(kinds);
      expect(
        document.commands.map(({ assignments }) =>
          assignments.map(({ name }) => name),
        ),
      ).toEqual(prefixes);
    },
  );

  it.each([
    ["a|b|c\n&>f", 5, 6],
    ["a|b|c\n\\\n&>f", 5, 6],
    ["x=$(a|b|c\n&>f) y", 9, 10],
    ["a|b|c # k\nd>e", 9, 10],
  ])(
    "rejects a native line fold without a standalone terminator in %j",
    async (source, start, end) => {
      const service = await freshRealByteService();
      await expect(service.loadParsedShellDocument(source)).resolves.toEqual({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "word_boundary",
        span: { start, end },
      });
    },
  );

  it.each([
    ["2>\nout X=1 Y=2 cat > a.md <<A\nx\nA", 2, 3],
    ["2>\r\nout X=1 Y=2 cat > a.md <<A\r\nx\r\nA", 2, 4],
    ["<<<\nz X=1 Y=2 cat > a.md <<A\nx\nA", 3, 4],
    [">\nf X=1 cat <<A\nx\nA", 1, 2],
    [">\nf cat", 1, 2],
    ["cat >\nf", 5, 6],
    ["cat <<<\nz", 7, 8],
    ["cat \\\n\n<<A\nx\nA", 6, 7],
    ["cat <<\nA\nx\nA", 6, 7],
    ["cat > a.md <<A &&\necho y\nbody\nA", 17, 18],
    ["cat <<A && \\\n\necho\nx\nA", 13, 14],
    ["cat <<A |\ngrep x\nbody\nA", 9, 10],
    ["cat <<A >\nf\nbody\nA", 9, 10],
  ])(
    "rejects a native statement line fold in %j",
    async (source, start, end) => {
      const service = await freshRealByteService();
      await expect(service.loadParsedShellDocument(source)).resolves.toEqual({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "word_boundary",
        span: { start, end },
      });
    },
  );

  it.each([
    [
      "2>out \\\nX=1 Y=2 cat > a.md <<A\nx\nA",
      ["redirected_statement"],
      [["X", "Y"]],
    ],
    [
      "X=1 \\\r\nY=2 cat > a.md <<A\r\nx\r\nA",
      ["redirected_statement"],
      [["X", "Y"]],
    ],
    ["X=$(\nfoo\n) cat > a.md <<A\nx\nA", ["redirected_statement"], [["X"]]],
    ["X='a\nb' cat > a.md <<A\nx\nA", ["redirected_statement"], [["X"]]],
    ["cat > 'a\nb' <<A\nx\nA", ["redirected_statement"], [[]]],
    ["X=(a\nb) cat f", ["command"], [["X"]]],
    ["cd d &&\ncat > a.md <<A\nx\nA", ["redirected_statement"], [[], []]],
    [
      "X=1 # c\nY=2 cat > a.md <<A\nx\nA",
      ["assignments", "redirected_statement"],
      [["Y"]],
    ],
    ["X=1 # c \\\nY=2 cat", ["assignments", "command"], [["Y"]]],
  ] as const)(
    "preserves atomic tokens and compound boundaries in %j",
    async (source, units, assignments) => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(service, source);
      expect(document.program.children.map(({ kind }) => kind)).toEqual(units);
      expect(
        document.commands.map((command) =>
          command.assignments.map(({ name }) => name),
        ),
      ).toEqual(assignments);
    },
  );

  it.each([
    ["subshell command", "time (\necho x\n)"],
    ["coprocess subshell", "coproc (\necho x\n)"],
    ["subshell in a substitution", "echo $(time (\n:\n))"],
    ["subshell after a writer", "cat > a.md <<A\nx\nA\ntime (\n:\n)"],
    ["redirected subshell", "(\necho x\n) >out"],
    ["compound statement", "{\n:\n} >out"],
    ["arithmetic compound", "((1\n+ 2)) >out"],
    ["if statement", "if :; then\n:\nfi >out"],
    ["while statement", "while false; do\n:\ndone >out"],
    ["for statement", "for x in a; do\n:\ndone >out"],
    ["C-style for statement", "for ((i=0; i<1; i++)); do\n:\ndone >out"],
    ["case statement", "case x in\nx) :;;\nesac >out"],
    ["function definition", "f() {\n:\n} >out"],
    ["test command", "[[ a &&\n b ]] >out"],
    ["pipeline", "echo a |\ncat"],
    ["list", "echo a &&\ncat"],
    ["array assignment", "X=(a\nb) echo x"],
    ["quoted operand", "echo > 'a\nb'"],
    ["process substitution operand", "echo > >(cat\ncat)"],
  ])("accepts legal multiline syntax in a %s", async (_label, source) => {
    const service = await freshRealByteService();
    const document = await loadRealDocument(service, source);
    expect(document.source).toBe(source);
  });

  it.each([
    "cat <<A | (\ncat\n)\nx\nA",
    "cat <<A | {\ncat\n}\nx\nA",
    "cat <<A | if :; then\ncat\nfi\nx\nA",
  ])(
    "rejects a compound folded into a heredoc header in %j",
    async (source) => {
      const service = await freshRealByteService();
      const start = source.indexOf("\n");
      await expect(service.loadParsedShellDocument(source)).resolves.toEqual({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "word_boundary",
        span: { start, end: start + 1 },
      });
    },
  );

  it.each(["\u000b", "\r", "\\ "])(
    "gives the line fold priority over an adjacent dropped gap %j",
    async (extra) => {
      const service = await freshRealByteService();
      await expect(
        service.loadParsedShellDocument("cat >\n" + extra + "f"),
      ).resolves.toEqual({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "word_boundary",
        span: { start: 5, end: 6 },
      });
    },
  );

  it.each([
    "cat <<A | ((1\n+2))\nx\nA",
    "cat <<A && ((1\n+ 2))\nx\nA",
    "cat <<A || ((1\n+ 2))\nx\nA",
    "cat <<A && ( ((1\n+ 2)) )\nx\nA",
    "cat <<A && for ((i=0; i<1; i++\n)); do :; done\nx\nA",
  ])(
    "keeps arithmetic newlines inside a heredoc header in %j",
    async (source) => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(service, source);
      const redirect = document.redirects.find(
        ({ kind }) => kind === "heredoc",
      );
      if (redirect?.kind !== "heredoc") throw new Error("expected a heredoc");
      const start = source.indexOf("\nx\n");
      expect(redirect.headerLineBreakSpan).toEqual({ start, end: start + 1 });
      expect(redirect.rawBodySpan).toEqual({
        start: start + 1,
        end: start + 3,
      });
    },
  );

  it.each([
    ["cat >a <<A\nx\\\nA\nA", { start: 14, end: 15 }],
    ["cat >a <<A\r\nx\\\r\nA\r\nA", { start: 16, end: 17 }],
    ["cat >a <<AB\nA\\\nB\nAB", { start: 17, end: 19 }],
  ])(
    "rejects a native terminator that disagrees with logical body lines in %j",
    async (source, span) => {
      const service = await freshRealByteService();
      await expect(service.loadParsedShellDocument(source)).resolves.toEqual({
        ok: false,
        reason: "invalid_heredoc",
        issue: "terminator_mismatch",
        span,
      });
    },
  );

  it.each([
    ["cat >a <<'A'\nx\\\nA\n", "x\\\n", "A"],
    ["cat >a <<A\nx\\\\\nA\n", "x\\\\\n", "A"],
    ["cat >a <<A\r\nx\\\\\r\nA\r\n", "x\\\\\r\n", "A"],
  ])(
    "keeps physical body bytes when Bash agrees in %j",
    async (source, body, delimiter) => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(service, source);
      const redirect = document.redirects.find(
        ({ kind }) => kind === "heredoc",
      );
      if (redirect?.kind !== "heredoc") throw new Error("expected a heredoc");
      expect(
        source.slice(redirect.rawBodySpan.start, redirect.rawBodySpan.end),
      ).toBe(body);
      expect(
        source.slice(
          redirect.terminatorSpan.start,
          redirect.terminatorSpan.end,
        ),
      ).toBe(delimiter);
    },
  );

  it("rejects a heredoc header that crosses an array assignment newline", async () => {
    const service = await freshRealByteService();
    await expect(
      service.loadParsedShellDocument("cat > a.md <<A && X=(a\nb)\nx\nA\n"),
    ).resolves.toEqual({
      ok: false,
      reason: "unsafe_shell_syntax",
      issue: "word_boundary",
      span: { start: 22, end: 23 },
    });
  });

  it.each(["X=(a\nb)", "X=(a\nb) cat f"])(
    "accepts a multiline array outside a heredoc header in %j",
    async (source) => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(service, source);
      expect(document.program.children.map(({ kind }) => kind)).toEqual(
        source.endsWith("cat f") ? ["command"] : ["assignments"],
      );
    },
  );

  it("keeps export declarations opaque", async () => {
    const service = await freshRealByteService();
    const source = "export X=1";
    const document = await loadRealDocument(service, source);

    expect(document.program.children).toEqual([
      {
        kind: "opaque",
        span: { start: 0, end: source.length },
        nodeType: "declaration_command",
        reason: "unsupported_construct",
      },
    ]);
  });

  it("reports a native missing node for a redirected standalone assignment", async () => {
    const service = await freshRealByteService();

    await expect(
      service.loadParsedShellDocument("X=1 >f"),
    ).resolves.toMatchObject({
      ok: false,
      reason: "unsafe_shell_syntax",
      issue: "missing_node",
    });
  });

  it("preserves the canonical list node span separately from its heredoc header", async () => {
    const service = await freshRealByteService();
    const source =
      "cd /tmp && python3 - <<'EOF'\nprint(1)\nEOF\ngit diff | cat";
    const result = await service.loadParsedShellDocument(source);

    expect(result.ok).toBe(true);
    if (!result.ok) return;
    const statement = result.document.program.children[0];
    expect(statement?.kind).toBe("redirected_statement");
    if (statement?.kind !== "redirected_statement") return;
    expect(statement.body.kind).toBe("list");
    if (statement.body.kind !== "list") return;
    expectSpan(source, statement.body.span, {
      start: 0,
      end: 18,
      text: "cd /tmp && python3",
    });

    const redirect = result.document.redirects[0];
    expect(redirect?.kind).toBe("heredoc");
    if (redirect?.kind !== "heredoc") return;
    expectSpan(source, redirect.headerSpan, {
      start: 0,
      end: 28,
      text: "cd /tmp && python3 - <<'EOF'",
    });
  });

  describe("heredoc header continuations", () => {
    it.each([
      ["cat <<EOF | cat >o", "pipeline", ["cat", "cat"], 0, 10, [1]],
      [
        "cat <<EOF | cat |& true >out",
        "pipeline",
        ["cat", "cat", "true"],
        0,
        10,
        [2],
      ],
      ["cat <<EOF && a >o", "list", ["cat", "a"], 0, 10, [1]],
      ["cat <<EOF || a >o", "list", ["cat", "a"], 0, 10, [1]],
      ["cat <<EOF && cat | cat", "list", ["cat", "cat", "cat"], 0, 10, []],
      ["cat <<EOF >o || cat | cat", "list", ["cat", "cat", "cat"], 0, 13, [0]],
      ["cat <<EOF | a && b", "list", ["cat", "a", "b"], 0, 10, []],
      ["a | cat <<EOF | b", "pipeline", ["a", "cat", "b"], 1, 14, []],
    ] as const)(
      "normalizes %s in source order",
      async (header, kind, commands, owner, leftEnd, redirectOwners) => {
        const service = await freshRealByteService();
        const source = header + "\nx\nEOF";
        const document = await loadRealDocument(service, source);
        const statement = document.program.children[0]!;
        expect(statement.kind).toBe(kind);
        expect(statement.span).toEqual({ start: 0, end: source.length });
        expect(
          document.commands.map(({ name }) =>
            name.kind === "literal" ? name.value : null,
          ),
        ).toEqual(commands);
        const heredoc = document.redirects.find(
          (entry) => entry.kind === "heredoc",
        )!;
        expect(heredoc.ownerId).toBe(owner);
        expect(heredoc.headerSpan).toEqual({
          start: document.commands[owner]!.span.start,
          end: header.length,
        });
        const left = service.foldParsedShellUnit<ParsedShellUnit | undefined>(
          statement,
          (unit, children) =>
            unit.kind === "redirected_statement" &&
            unit.redirectIds.includes(heredoc.id)
              ? unit
              : children.find((entry) => entry !== undefined),
        );
        expect(left?.span.end).toBe(leftEnd);
        expect(
          document.redirects
            .filter((entry) => entry.kind !== "heredoc")
            .map((entry) => entry.ownerId),
        ).toEqual(redirectOwners);
      },
    );
  });

  describe("native infix grouping", () => {
    const span = (start: number, end: number) => ({ start, end });
    const command = (
      start: number,
      end: number,
      commandId: number,
    ): ParsedShellUnit => ({
      kind: "command",
      span: span(start, end),
      commandId,
    });
    const redirected = (
      start: number,
      end: number,
      body: ParsedShellUnit,
      redirectIds: number[],
    ): ParsedShellUnit => ({
      kind: "redirected_statement",
      span: span(start, end),
      body,
      redirectIds,
    });
    const operatorKinds = {
      "&&": "and",
      "||": "or",
      "|": "pipe",
      "|&": "pipe_stderr",
    } as const;
    const operator = (
      text: ParsedShellOperator["text"],
      start: number,
      end: number,
    ): ParsedShellOperator => ({
      kind: operatorKinds[text],
      text,
      span: span(start, end),
    });
    const list = (
      start: number,
      end: number,
      children: ParsedShellUnit[],
      operators: ParsedShellOperator[],
    ): ParsedShellUnit => ({
      kind: "list",
      span: span(start, end),
      children,
      operators,
    });
    const pipeline = (
      start: number,
      end: number,
      children: ParsedShellUnit[],
      operators: ParsedShellOperator[],
    ): ParsedShellUnit => ({
      kind: "pipeline",
      span: span(start, end),
      children,
      operators,
    });
    const program = (
      end: number,
      children: ParsedShellUnit[],
      boundaries: ParsedShellDocument["program"]["boundaries"] = [],
    ): ParsedShellDocument["program"] => ({
      kind: "program",
      span: span(0, end),
      children,
      boundaries,
    });

    it.each([
      [
        "a|b|c && e",
        program(10, [
          list(
            0,
            10,
            [
              pipeline(
                0,
                5,
                [command(0, 1, 0), command(2, 3, 1), command(4, 5, 2)],
                [operator("|", 1, 2), operator("|", 3, 4)],
              ),
              command(9, 10, 3),
            ],
            [operator("&&", 6, 8)],
          ),
        ]),
      ],
      [
        "cd x && cmd 2>&1 | head",
        program(23, [
          list(
            0,
            23,
            [
              command(0, 4, 0),
              pipeline(
                8,
                23,
                [redirected(8, 16, command(8, 11, 1), [0]), command(19, 23, 2)],
                [operator("|", 17, 18)],
              ),
            ],
            [operator("&&", 5, 7)],
          ),
        ]),
      ],
      [
        "a && b|c > f && d",
        program(17, [
          list(
            0,
            17,
            [
              command(0, 1, 0),
              pipeline(
                5,
                12,
                [command(5, 6, 1), redirected(7, 12, command(7, 8, 2), [0])],
                [operator("|", 6, 7)],
              ),
              command(16, 17, 3),
            ],
            [operator("&&", 2, 4), operator("&&", 13, 15)],
          ),
        ]),
      ],
      [
        "a|b 2>&1|c && d",
        program(15, [
          list(
            0,
            15,
            [
              pipeline(
                0,
                10,
                [
                  command(0, 1, 0),
                  redirected(2, 8, command(2, 3, 1), [0]),
                  command(9, 10, 2),
                ],
                [operator("|", 1, 2), operator("|", 8, 9)],
              ),
              command(14, 15, 3),
            ],
            [operator("&&", 11, 13)],
          ),
        ]),
      ],
      [
        "a | b && c > f | d && e",
        program(23, [
          list(
            0,
            23,
            [
              pipeline(
                0,
                5,
                [command(0, 1, 0), command(4, 5, 1)],
                [operator("|", 2, 3)],
              ),
              pipeline(
                9,
                18,
                [redirected(9, 14, command(9, 10, 2), [0]), command(17, 18, 3)],
                [operator("|", 15, 16)],
              ),
              command(22, 23, 4),
            ],
            [operator("&&", 6, 8), operator("&&", 19, 21)],
          ),
        ]),
      ],
      [
        "a|&b && c",
        program(9, [
          list(
            0,
            9,
            [
              pipeline(
                0,
                4,
                [command(0, 1, 0), command(3, 4, 1)],
                [operator("|&", 1, 3)],
              ),
              command(8, 9, 2),
            ],
            [operator("&&", 5, 7)],
          ),
        ]),
      ],
      [
        "a|b|c && e &",
        program(
          12,
          [
            list(
              0,
              10,
              [
                pipeline(
                  0,
                  5,
                  [command(0, 1, 0), command(2, 3, 1), command(4, 5, 2)],
                  [operator("|", 1, 2), operator("|", 3, 4)],
                ),
                command(9, 10, 3),
              ],
              [operator("&&", 6, 8)],
            ),
          ],
          [{ kind: "background", text: "&", span: span(11, 12) }],
        ),
      ],
      [
        "x && a|b|c; d>e",
        program(
          15,
          [
            list(
              0,
              10,
              [
                command(0, 1, 0),
                pipeline(
                  5,
                  10,
                  [command(5, 6, 1), command(7, 8, 2), command(9, 10, 3)],
                  [operator("|", 6, 7), operator("|", 8, 9)],
                ),
              ],
              [operator("&&", 2, 4)],
            ),
            redirected(12, 15, command(12, 13, 4), [0]),
          ],
          [{ kind: "semicolon", text: ";", span: span(10, 11) }],
        ),
      ],
      [
        "cat <<'EOF' | python3 | tee out.md && ls\nx\nEOF",
        program(46, [
          list(
            0,
            46,
            [
              pipeline(
                0,
                34,
                [
                  redirected(0, 12, command(0, 3, 0), [0]),
                  command(14, 21, 1),
                  command(24, 34, 2),
                ],
                [operator("|", 12, 13), operator("|", 22, 23)],
              ),
              command(38, 40, 3),
            ],
            [operator("&&", 35, 37)],
          ),
        ]),
      ],
      [
        "a && cat <<A | python3 | tee o && ls\nx\nA",
        program(40, [
          list(
            0,
            40,
            [
              command(0, 1, 0),
              pipeline(
                5,
                30,
                [
                  redirected(5, 13, command(5, 8, 1), [0]),
                  command(15, 22, 2),
                  command(25, 30, 3),
                ],
                [operator("|", 13, 14), operator("|", 23, 24)],
              ),
              command(34, 36, 4),
            ],
            [operator("&&", 2, 4), operator("&&", 31, 33)],
          ),
        ]),
      ],
      [
        "a || b && c | d > f",
        program(19, [
          redirected(
            0,
            19,
            list(
              0,
              15,
              [
                command(0, 1, 0),
                command(5, 6, 1),
                pipeline(
                  10,
                  15,
                  [command(10, 11, 2), command(14, 15, 3)],
                  [operator("|", 12, 13)],
                ),
              ],
              [operator("||", 2, 4), operator("&&", 7, 9)],
            ),
            [0],
          ),
        ]),
      ],
      [
        "x | cd d && cat > f <<A\nx\nA",
        program(27, [
          redirected(
            0,
            27,
            list(
              0,
              15,
              [
                pipeline(
                  0,
                  8,
                  [command(0, 1, 0), command(4, 8, 1)],
                  [operator("|", 2, 3)],
                ),
                command(12, 15, 2),
              ],
              [operator("&&", 9, 11)],
            ),
            [0, 1],
          ),
        ]),
      ],
      [
        "{ a; } >f | b && c",
        program(18, [
          list(
            0,
            18,
            [
              pipeline(
                0,
                13,
                [
                  redirected(
                    0,
                    9,
                    {
                      kind: "opaque",
                      span: span(0, 6),
                      nodeType: "compound_statement",
                      reason: "control_body",
                    },
                    [],
                  ),
                  command(12, 13, 0),
                ],
                [operator("|", 10, 11)],
              ),
              command(17, 18, 1),
            ],
            [operator("&&", 14, 16)],
          ),
        ]),
      ],
      [
        "a | b && c | d || e",
        program(19, [
          list(
            0,
            19,
            [
              pipeline(
                0,
                5,
                [command(0, 1, 0), command(4, 5, 1)],
                [operator("|", 2, 3)],
              ),
              pipeline(
                9,
                14,
                [command(9, 10, 2), command(13, 14, 3)],
                [operator("|", 11, 12)],
              ),
              command(18, 19, 4),
            ],
            [operator("&&", 6, 8), operator("||", 15, 17)],
          ),
        ]),
      ],
      // Known limit: Bash negates the whole pipeline. The parser keeps ! on the first stage.
      [
        "! a|b|c && e",
        program(12, [
          list(
            0,
            12,
            [
              pipeline(
                0,
                7,
                [
                  {
                    kind: "opaque",
                    span: span(0, 3),
                    nodeType: "negated_command",
                    reason: "unsupported_construct",
                  },
                  command(4, 5, 0),
                  command(6, 7, 1),
                ],
                [operator("|", 3, 4), operator("|", 5, 6)],
              ),
              command(11, 12, 2),
            ],
            [operator("&&", 8, 10)],
          ),
        ]),
      ],
    ] as const)(
      "pins the units, spans, operators and redirects of %s",
      async (source, expected) => {
        const service = await freshRealByteService();
        const document = await loadRealDocument(service, source);
        expect(document.program).toEqual(expected);
        service.assertValidParsedShellDocument(document);
      },
    );

    // Substitution interiors are opaque, so infix reassembly cannot reach them.
    it("keeps substitution interiors opaque in the published document", async () => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(service, "x=$(a|b|c && e)");
      expect(document.program.children).toMatchObject([
        {
          kind: "assignments",
          span: span(0, 15),
          assignments: [
            {
              name: "x",
              value: {
                kind: "nonliteral",
                syntax: "command_substitution",
                reason: "dynamic_child",
                rawSpan: span(2, 15),
                nodeTypes: ["command_substitution"],
              },
            },
          ],
        },
      ]);
      service.assertValidParsedShellDocument(document);
    });

    it("throws if a nested infix wrapper carries a heredoc", async () => {
      const service = await freshRealByteService();
      const source = "a | b <<E\nx\nE";
      const wrapper = redirected(
        0,
        source.length,
        pipeline(
          0,
          5,
          [command(0, 1, 0), command(4, 5, 1)],
          [operator("|", 2, 3)],
        ),
        [0],
      );
      expect(() =>
        service.shellParserTestHooks.infixTokens(wrapper, {
          source,
          redirectByNativeId: new Map([[0, { kind: "heredoc" }]]),
        }),
      ).toThrow("nested infix heredoc wrapper");
    });

    it.each([
      [
        "a && b | c",
        pipeline(
          0,
          10,
          [
            list(
              0,
              6,
              [command(0, 1, 0), command(5, 6, 1)],
              [operator("&&", 2, 4)],
            ),
            command(9, 10, 2),
          ],
          [operator("|", 7, 8)],
        ),
        "infix operand",
      ],
      [
        "a && b || c",
        list(
          0,
          11,
          [
            list(
              0,
              6,
              [command(0, 1, 0), command(5, 6, 1)],
              [operator("&&", 2, 4)],
            ),
            command(10, 11, 2),
          ],
          [operator("||", 7, 9)],
        ),
        "infix operand",
      ],
      [
        "a && b",
        pipeline(
          0,
          6,
          [command(0, 1, 0), command(5, 6, 1)],
          [operator("&&", 2, 4)],
        ),
        "infix operator",
      ],
      [
        "a | b",
        list(0, 5, [command(0, 1, 0), command(4, 5, 1)], [operator("|", 2, 3)]),
        "infix operator",
      ],
      [
        "a | b",
        pipeline(0, 5, [command(0, 1, 0), command(4, 5, 1)], []),
        "operator count",
      ],
    ] as const)(
      "rejects a malformed unit for %s (%s, %s)",
      async (source, statement, issue) => {
        const service = await freshRealByteService();
        const document = await loadRealDocument(service, source);
        expect(() => {
          service.assertValidParsedShellDocument({
            ...document,
            program: program(source.length, [statement]),
          });
        }).toThrow(new RegExp(issue + "$"));
      },
    );
  });

  describe("parsed shell document validation", () => {
    it("rejects deletion of the synthetic dash from an owned heredoc", async () => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(
        service,
        "tee - <<EOF >/dev/null\nx\nEOF",
      );
      const command = document.commands[0]!;
      expect(command.arguments).toMatchObject([{ synthetic: true }]);
      expect(() => {
        service.assertValidParsedShellDocument({
          ...document,
          commands: [{ ...command, arguments: [] }],
        });
      }).toThrow(/heredoc stdin argument gap$/);
    });

    it.each(["cat -", "cat - >f <<EOF\nx\nEOF"])(
      "rejects a well-formed synthetic dash outside the recovery gap for %s",
      async (source) => {
        const service = await freshRealByteService();
        const recovered = await loadRealDocument(
          service,
          "cat - <<EOF\nx\nEOF",
        );
        const plain = await loadRealDocument(service, source);
        const dash = recovered.commands[0]!.arguments[0]!;
        expect(dash.synthetic).toBe(true);
        expect(() => {
          service.assertValidParsedShellDocument({
            ...plain,
            commands: [{ ...plain.commands[0]!, arguments: [dash] }],
          });
        }).toThrow(/heredoc stdin argument gap$/);
      },
    );

    it.each(["header argument", "continuation argument"] as const)(
      "rejects a synthetic dash in a %s",
      async (location) => {
        const service = await freshRealByteService();
        const recovery = await loadRealDocument(service, "cat - <<EOF\nx\nEOF");
        const dash = recovery.commands[0]!.arguments[0]!;
        if (dash.word.kind !== "literal")
          throw new Error("expected literal dash");
        const source =
          location === "header argument"
            ? "cat <<EOF -\nx\nEOF"
            : "cat <<EOF && cat -\nx\nEOF";
        const document = await loadRealDocument(service, source);
        const heredoc = document.redirects.find(
          (redirect) => redirect.kind === "heredoc",
        )!;
        const start = source.indexOf("-");
        const span = { start, end: start + 1 };
        const forged = {
          ...dash,
          word: {
            ...dash.word,
            rawSpan: span,
            projection: { ...dash.word.projection, span },
          },
        };
        const corrupt =
          location === "header argument"
            ? {
                ...document,
                redirects: [{ ...heredoc, header: { arguments: [forged] } }],
              }
            : {
                ...document,
                commands: [
                  document.commands[0]!,
                  { ...document.commands[1]!, arguments: [forged] },
                ],
              };
        expectParsedShellDocumentInvariant(service, corrupt, location);
      },
    );

    it.each([
      [
        "if list",
        "if_statement",
        "if true; then echo x; fi && cat <<EOF\nbody\nEOF",
      ],
      [
        "for list",
        "for_statement",
        "for x in x; do echo x; done && cat <<EOF\nbody\nEOF",
      ],
      [
        "while list",
        "while_statement",
        "while true; do echo x; done && cat <<EOF\nbody\nEOF",
      ],
      ["subshell list", "subshell", "(echo x) && cat <<EOF\nbody\nEOF"],
      [
        "if pipeline",
        "if_statement",
        "if true; then echo x; fi | cat <<EOF\nbody\nEOF",
      ],
      [
        "for pipeline",
        "for_statement",
        "for x in x; do echo x; done | cat <<EOF\nbody\nEOF",
      ],
      [
        "while pipeline",
        "while_statement",
        "while true; do echo x; done | cat <<EOF\nbody\nEOF",
      ],
      ["subshell pipeline", "subshell", "(echo x) | cat <<EOF\nbody\nEOF"],
    ] as const)(
      "accepts a leading opaque %s before a heredoc-bearing command",
      async (_label, nodeType, source) => {
        const service = await freshRealByteService();
        const document = await loadRealDocument(service, source);
        expect(opaqueUnits(document.program)).toEqual([
          {
            kind: "opaque",
            nodeType,
            reason: "control_body",
            span: { start: 0, end: source.search(/ (?:&&|\|) cat/) },
          },
        ]);
        expect(() => {
          service.assertValidParsedShellDocument(document);
        }, source).not.toThrow();
      },
    );

    it("rejects malformed standalone assignment units", async () => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(service, "X=1 Y=2");
      const unit = document.program.children[0];
      if (unit?.kind !== "assignments")
        throw new Error("expected an assignments unit");

      const corruptions = [
        ["empty assignment list", { ...unit, assignments: [] }],
        [
          "assignments out of source order",
          { ...unit, assignments: [...unit.assignments].reverse() },
        ],
        [
          "assignment outside the unit span",
          { ...unit, span: { ...unit.span, end: 3 } },
        ],
      ] as const;

      for (const [label, corrupted] of corruptions)
        expectParsedShellDocumentInvariant(
          service,
          {
            ...document,
            program: { ...document.program, children: [corrupted] },
          },
          label,
        );
    });

    it("rejects malformed opaque units", async () => {
      const service = await freshRealByteService();
      const source = "if true; then echo x; fi";
      const document = await loadRealDocument(service, source);
      const opaque = document.program.children[0];
      if (
        document.program.children.length !== 1 ||
        opaque?.kind !== "opaque" ||
        opaque.nodeType !== "if_statement"
      )
        throw new Error("test opaque if document is incomplete");

      const corruptions: readonly Readonly<{
        label: string;
        document: ParsedShellDocument;
      }>[] = [
        {
          label: "empty opaque node type",
          document: {
            ...document,
            program: {
              ...document.program,
              children: [{ ...opaque, nodeType: "" }],
            },
          },
        },
        {
          label: "opaque span outside the source",
          document: {
            ...document,
            program: {
              ...document.program,
              children: [
                { ...opaque, span: { ...opaque.span, end: source.length + 1 } },
              ],
            },
          },
        },
      ];

      for (const corruption of corruptions)
        expectParsedShellDocumentInvariant(
          service,
          corruption.document,
          corruption.label,
        );
    });

    it.each([
      ["direct cat", "cat README.md;"],
      ["Bash wrapper", "bash -c 'cat README.md';"],
    ] as const)(
      "retains the exact terminal semicolon for %s",
      async (_label, source) => {
        const service = await freshRealByteService();
        const document = await loadRealDocument(service, source);
        const terminalStart = source.length - 1;

        expect(document.program.children).toEqual([
          {
            kind: "command",
            span: { start: 0, end: terminalStart },
            commandId: 0,
          },
        ]);
        expect(document.program.boundaries).toEqual([
          {
            kind: "semicolon",
            text: ";",
            span: { start: terminalStart, end: source.length },
          },
        ]);
        expect(() => {
          service.assertValidParsedShellDocument(document);
        }).not.toThrow();
      },
    );

    it("retains the terminal semicolon after the cat-heredoc comment suffix", async () => {
      const service = await freshRealByteService();
      const source = "cat > README.md <<'EOF'\nhello\nEOF\n:;# << comment";
      const document = await loadRealDocument(service, source);
      const terminalStart = source.indexOf(";", source.lastIndexOf("\n") + 1);
      const newlineStart = source.lastIndexOf("\n", terminalStart);

      expect(
        document.program.children.map(({ kind, span }) => ({ kind, span })),
      ).toEqual([
        {
          kind: "redirected_statement",
          span: { start: 0, end: newlineStart },
        },
        {
          kind: "command",
          span: { start: newlineStart + 1, end: terminalStart },
        },
      ]);
      expect(document.program.boundaries).toEqual([
        {
          kind: "newline",
          text: "\n",
          span: { start: newlineStart, end: newlineStart + 1 },
        },
        {
          kind: "semicolon",
          text: ";",
          span: { start: terminalStart, end: terminalStart + 1 },
        },
      ]);
      expect(() => {
        service.assertValidParsedShellDocument(document);
      }).not.toThrow();
    });

    it("accepts real normalized controls from every producer family", async () => {
      const service = await freshRealByteService();
      const controls = new Set([
        "sh -c 'cat README.md'",
        "sh -lc 'cat README.md'",
        "sh -cl 'cat README.md'",
        "bash -c 'cat README.md'",
        "bash -lc 'cat README.md'",
        "bash -cl 'cat README.md'",
        "zsh -c 'cat README.md'",
        "zsh -lc 'cat README.md'",
        "zsh -cl 'cat README.md'",
        "python -c 'print(1)'",
        'python3 -c "print(1)"',
        "node -e 'console.log(1)'",
        "nodejs -e 'console.log(1)'",
        "ruby -e 'puts 1'",
        "perl -e 'print 1'",
        "lua -e 'print(1)'",
        "php -r 'echo 1;'",
        "Rscript -e 'print(1)'",
        "R -e 'print(1)'",
        "env FOO=one /usr/bin/python3 -c 'print(1)'",
        "FOO=one python3 -c 'print(1)'",
        "zsh -lc cat",
        "python3 - <<'EOF'\nprint(1)\nEOF",
        "env FOO=one python3 - <<'EOF'\nprint(1)\nEOF",
        "python3 -u - <<'EOF'\nprint(1)\nEOF",
        "bash -c 'bash -c \"echo hi\"'",
        `bash -c "cat '"`,
        ...shellParserCorpus
          .filter((fixture) => fixture.expected.ok)
          .map((fixture) => fixture.source),
      ]);

      for (const source of controls) {
        const document = await loadRealDocument(service, source);
        expect(() => {
          service.assertValidParsedShellDocument(document);
        }, source).not.toThrow();
      }
    });

    it("accepts synthetic dash records for a non-interpreter", async () => {
      const service = await freshRealByteService();
      const recorded = await loadRealDocument(
        service,
        "cat - <<EOF\nprint(1)\nEOF",
      );
      const recordedCommand = recorded.commands[0];
      const recordedDash = recordedCommand?.arguments[0];
      if (
        recordedCommand === undefined ||
        recordedDash === undefined ||
        !recordedDash.synthetic ||
        recordedDash.word.kind !== "literal" ||
        recordedDash.word.syntax !== "synthetic" ||
        recordedDash.word.value !== "-"
      )
        throw new Error("test recorded synthetic dash is incomplete");
      expect(() => {
        service.assertValidParsedShellDocument(recorded);
      }).not.toThrow();
    });

    it("rejects ordinary arguments marked synthetic", async () => {
      const service = await freshRealByteService();
      const source = "cat REVIEW-SYNTHETIC.md";
      const document = await loadRealDocument(service, source);
      const command = document.commands[0];
      const argument = command?.arguments[0];
      const unit = document.program.children[0];
      if (
        document.commands.length !== 1 ||
        command === undefined ||
        command.arguments.length !== 1 ||
        argument === undefined ||
        argument.synthetic ||
        argument.word.kind !== "literal" ||
        argument.word.syntax === "synthetic" ||
        unit?.kind !== "command" ||
        unit.span.start !== 0 ||
        unit.span.end !== source.length
      )
        throw new Error("test ordinary argument record is incomplete");

      const corruptions: readonly Readonly<{
        label: string;
        document: ParsedShellDocument;
      }>[] = [
        {
          label: "ordinary argument marked synthetic",
          document: {
            ...document,
            commands: [
              {
                ...command,
                arguments: [{ ...argument, synthetic: true }],
              },
            ],
          },
        },
        {
          label: "synthetic marker with shortened sole command unit",
          document: {
            ...document,
            commands: [
              {
                ...command,
                arguments: [{ ...argument, synthetic: true }],
              },
            ],
            program: {
              ...document.program,
              children: [{ ...unit, span: { start: 0, end: 3 } }],
            },
          },
        },
      ];
      for (const corruption of corruptions)
        expectParsedShellDocumentInvariant(
          service,
          corruption.document,
          corruption.label,
        );
    });

    it("rejects synthetic dash words marked ordinary without an invocation", async () => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(
        service,
        "python3 foo - <<EOF\nprint(1)\nEOF",
      );
      const command = document.commands[0];
      const dash = command?.arguments.find(
        (argument) =>
          argument.synthetic &&
          argument.word.kind === "literal" &&
          argument.word.syntax === "synthetic" &&
          argument.word.value === "-",
      );
      if (
        command === undefined ||
        dash === undefined ||
        !dash.synthetic ||
        dash.word.kind !== "literal" ||
        dash.word.syntax !== "synthetic" ||
        dash.word.value !== "-"
      )
        throw new Error("test synthetic dash record is incomplete");

      expect(() => {
        service.assertValidParsedShellDocument({
          ...document,
          commands: [
            {
              ...command,
              arguments: command.arguments.map((argument) =>
                argument === dash
                  ? { ...argument, synthetic: false }
                  : argument,
              ),
            },
          ],
        });
      }).toThrow("parsed shell document invariant: command argument synthetic");
    });

    it("rejects one-field indexed identity and redirect-membership corruptions", async () => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(
        service,
        "python3 -c 'print(1)' >/tmp/out3",
      );
      const command = document.commands[0];
      const redirect = document.redirects[0];
      if (command === undefined || redirect === undefined)
        throw new Error("test inline redirect document is incomplete");

      const corruptions: readonly Readonly<{
        label: string;
        document: ParsedShellDocument;
      }>[] = [
        {
          label: "stored command ID",
          document: {
            ...document,
            commands: [{ ...command, id: command.id + 1 }],
          },
        },
        {
          label: "unlisted owned redirect",
          document: {
            ...document,
            commands: [{ ...command, redirectIds: [] }],
          },
        },
        {
          label: "duplicate owned redirect ID",
          document: {
            ...document,
            commands: [
              {
                ...command,
                redirectIds: [redirect.id, redirect.id],
              },
            ],
          },
        },
        {
          label: "unknown owned redirect ID",
          document: {
            ...document,
            commands: [{ ...command, redirectIds: [999] }],
          },
        },
        {
          label: "stored redirect ID",
          document: {
            ...document,
            redirects: [{ ...redirect, id: redirect.id + 1 }],
          },
        },
        {
          label: "redirect owner",
          document: {
            ...document,
            redirects: [{ ...redirect, ownerId: command.id + 1 }],
          },
        },
      ];

      for (const corruption of corruptions)
        expectParsedShellDocumentInvariant(
          service,
          corruption.document,
          corruption.label,
        );
    });

    it("rejects one-field heredoc redirect corruptions", async () => {
      const service = await freshRealByteService();
      const nestedDocument = await loadRealDocument(
        service,
        "python3 - <<EOF >out\nx\nEOF",
      );
      const nestedHeredoc = nestedDocument.redirects.find(
        (redirect) => redirect.kind === "heredoc",
      );
      if (nestedHeredoc === undefined)
        throw new Error("test nested heredoc invocation is incomplete");
      const nestedRedirectId = nestedHeredoc.nestedRedirectIds[0];
      const nestedRedirect =
        nestedRedirectId === undefined
          ? undefined
          : nestedDocument.redirects[nestedRedirectId];
      if (nestedRedirect?.kind !== "file")
        throw new Error("test nested heredoc redirect is incomplete");
      const corruptions: readonly Readonly<{
        label: string;
        document: ParsedShellDocument;
      }>[] = [
        {
          label: "heredoc owner",
          document: {
            ...nestedDocument,
            redirects: nestedDocument.redirects.map((redirect) =>
              redirect.id === nestedHeredoc.id
                ? { ...redirect, ownerId: redirect.ownerId + 1 }
                : redirect,
            ),
          },
        },
        {
          label: "heredoc header line break",
          document: {
            ...nestedDocument,
            redirects: nestedDocument.redirects.map((redirect) =>
              redirect.id === nestedHeredoc.id
                ? {
                    ...redirect,
                    headerLineBreakSpan: {
                      ...nestedHeredoc.headerLineBreakSpan,
                      start: nestedHeredoc.headerLineBreakSpan.start + 1,
                    },
                  }
                : redirect,
            ),
          },
        },
        {
          label: "heredoc raw body",
          document: {
            ...nestedDocument,
            redirects: nestedDocument.redirects.map((redirect) =>
              redirect.id === nestedHeredoc.id
                ? {
                    ...redirect,
                    rawBodySpan: {
                      ...nestedHeredoc.rawBodySpan,
                      end: nestedHeredoc.rawBodySpan.end - 1,
                    },
                  }
                : redirect,
            ),
          },
        },
        {
          label: "heredoc nested redirect ID",
          document: {
            ...nestedDocument,
            redirects: nestedDocument.redirects.map((redirect) =>
              redirect.id === nestedHeredoc.id
                ? { ...redirect, nestedRedirectIds: [999] }
                : redirect,
            ),
          },
        },
      ];

      for (const corruption of corruptions)
        expectParsedShellDocumentInvariant(
          service,
          corruption.document,
          corruption.label,
        );
    });

    it("rejects one-field malformed program boundary records", async () => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(
        service,
        "echo one; echo two; echo three",
      );
      const [firstBoundary, secondBoundary] = document.program.boundaries;
      if (firstBoundary === undefined || secondBoundary === undefined)
        throw new Error("test program boundaries are incomplete");

      const placementDocument = await loadRealDocument(
        service,
        "printf ';'; cat README.md",
      );
      const placementBoundary = placementDocument.program.boundaries[0];
      const quotedSemicolon = placementDocument.source.indexOf(";");
      if (placementBoundary === undefined || quotedSemicolon < 0)
        throw new Error("test boundary placement document is incomplete");

      const corruptions: readonly Readonly<{
        label: string;
        document: ParsedShellDocument;
      }>[] = [
        {
          label: "non-integer boundary span",
          document: {
            ...document,
            program: {
              ...document.program,
              boundaries: [
                {
                  ...firstBoundary,
                  span: { ...firstBoundary.span, start: 0.5 },
                },
                secondBoundary,
              ],
            },
          },
        },
        {
          label: "out-of-bounds boundary span",
          document: {
            ...document,
            program: {
              ...document.program,
              boundaries: [
                {
                  ...firstBoundary,
                  span: {
                    ...firstBoundary.span,
                    end: document.source.length + 1,
                  },
                },
                secondBoundary,
              ],
            },
          },
        },
        {
          label: "boundary kind",
          document: {
            ...document,
            program: {
              ...document.program,
              boundaries: [
                { ...firstBoundary, kind: "background" },
                secondBoundary,
              ],
            },
          } as unknown as ParsedShellDocument,
        },
        {
          label: "boundary text",
          document: {
            ...document,
            program: {
              ...document.program,
              boundaries: [{ ...firstBoundary, text: "&" }, secondBoundary],
            },
          } as unknown as ParsedShellDocument,
        },
        {
          label: "boundary source slice",
          document: {
            ...document,
            program: {
              ...document.program,
              boundaries: [
                {
                  ...firstBoundary,
                  span: { start: 0, end: 1 },
                },
                secondBoundary,
              ],
            },
          },
        },
        {
          label: "overlapping boundaries",
          document: {
            ...document,
            program: {
              ...document.program,
              boundaries: [
                firstBoundary,
                { ...secondBoundary, span: firstBoundary.span },
              ],
            },
          },
        },
        {
          label: "boundary order",
          document: {
            ...document,
            program: {
              ...document.program,
              boundaries: [secondBoundary, firstBoundary],
            },
          },
        },
        {
          label: "boundary inside a child",
          document: {
            ...placementDocument,
            program: {
              ...placementDocument.program,
              boundaries: [
                {
                  ...placementBoundary,
                  span: { start: quotedSemicolon, end: quotedSemicolon + 1 },
                },
              ],
            },
          },
        },
      ];

      for (const corruption of corruptions)
        expectParsedShellDocumentInvariant(
          service,
          corruption.document,
          corruption.label,
        );
    });

    it("requires command units to reference every command once in source order", async () => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(
        service,
        "echo hi; cat README.md",
      );
      const [first, second] = document.program.children;
      if (
        first?.kind !== "command" ||
        second?.kind !== "command" ||
        first.commandId !== 0 ||
        second.commandId !== 1
      )
        throw new Error("test command unit records are incomplete");

      const corruptions: readonly Readonly<{
        label: string;
        document: ParsedShellDocument;
      }>[] = [
        {
          label: "substituted first command unit",
          document: {
            ...document,
            program: {
              ...document.program,
              children: [{ ...first, commandId: second.commandId }, second],
            },
          },
        },
        {
          label: "swapped command units",
          document: {
            ...document,
            program: {
              ...document.program,
              children: [
                { ...first, commandId: second.commandId },
                { ...second, commandId: first.commandId },
              ],
            },
          },
        },
        {
          label: "omitted command unit",
          document: {
            ...document,
            program: {
              ...document.program,
              children: [first],
            },
          },
        },
      ];

      for (const corruption of corruptions)
        expectParsedShellDocumentInvariant(
          service,
          corruption.document,
          corruption.label,
        );
    });

    it("requires a sole command unit to contain its full command", async () => {
      const service = await freshRealByteService();
      for (const [label, source, end] of [
        ["short sole command unit", "cat README.md", 12],
        ["detached sole command argument", "cat README.md", 3],
        ["short direct here-string unit", "cat <<<value", 11],
      ] as const) {
        const document = await loadRealDocument(service, source);
        const [unit] = document.program.children;
        if (
          document.program.children.length !== 1 ||
          unit?.kind !== "command" ||
          unit.span.end <= end
        )
          throw new Error("test sole command unit is incomplete");

        expectParsedShellDocumentInvariant(
          service,
          {
            ...document,
            program: {
              ...document.program,
              children: [{ ...unit, span: { ...unit.span, end } }],
            },
          },
          label,
        );
      }
    });

    it("ties normalized command members to their owning command span", async () => {
      const service = await freshRealByteService();
      const multiCommand = await loadRealDocument(
        service,
        "echo hi; cat README.md",
      );
      const [echoCommand, catCommand] = multiCommand.commands;
      const echoArgument = echoCommand?.arguments[0];
      if (
        echoCommand === undefined ||
        catCommand === undefined ||
        echoArgument === undefined
      )
        throw new Error("test command records are incomplete");

      const narrowed = await loadRealDocument(service, "cat README.md >out");
      const narrowedCommand = narrowed.commands[0];
      if (narrowedCommand === undefined)
        throw new Error("test narrowed command is incomplete");

      const corruptions: readonly Readonly<{
        label: string;
        document: ParsedShellDocument;
      }>[] = [
        {
          label: "cross-command name",
          document: {
            ...multiCommand,
            commands: [{ ...echoCommand, name: catCommand.name }, catCommand],
          },
        },
        {
          label: "cross-command argument",
          document: {
            ...multiCommand,
            commands: [
              { ...echoCommand, arguments: [catCommand.arguments[0]!] },
              catCommand,
            ],
          },
        },
        {
          label: "narrowed command span",
          document: {
            ...narrowed,
            commands: [
              {
                ...narrowedCommand,
                span: {
                  start: narrowedCommand.span.start,
                  end: narrowedCommand.name.rawSpan.end,
                },
              },
            ],
          },
        },
      ];

      for (const corruption of corruptions)
        expectParsedShellDocumentInvariant(
          service,
          corruption.document,
          corruption.label,
        );
    });

    it("validates numeric descriptor tokens against their declared source spans", async () => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(service, "cat 12>out");
      const redirect = document.redirects[0];
      if (redirect?.kind !== "file" || redirect.descriptor?.kind !== "number")
        throw new Error("test numeric descriptor is incomplete");
      expect(() => {
        service.assertValidParsedShellDocument(document);
      }).not.toThrow();
      for (const descriptor of [
        { ...redirect.descriptor, value: "13" },
        { ...redirect.descriptor, rawSpan: { start: 5, end: 7 } },
      ]) {
        expectParsedShellDocumentInvariant(
          service,
          {
            ...document,
            redirects: [{ ...redirect, descriptor }],
          },
          "numeric descriptor corruption",
        );
      }
    });

    it("rejects co-mutated heredoc continuation boundaries", async () => {
      const service = await freshRealByteService();
      const document = await loadRealDocument(
        service,
        "cat <<EOF | sed '|' | cat >o\nx\nEOF",
      );
      const [statement] = document.program.children;
      if (statement?.kind !== "pipeline")
        throw new Error("expected a pipeline");
      const [owner, middle, last] = statement.children;
      if (
        owner?.kind !== "redirected_statement" ||
        middle === undefined ||
        last === undefined
      )
        throw new Error("expected three stages");
      const [firstPipe, secondPipe] = statement.operators;

      const withPipeline = (
        pipeline: ParsedShellUnit,
      ): ParsedShellDocument => ({
        ...document,
        program: { ...document.program, children: [pipeline] },
      });
      expectParsedShellDocumentInvariant(
        service,
        withPipeline({
          ...statement,
          children: [
            { ...owner, span: { ...owner.span, end: owner.span.end - 1 } },
            middle,
            last,
          ],
        }),
        "wrapper ends before the operator",
      );

      const quotedPipe = document.source.indexOf("'|'") + 1;
      expectParsedShellDocumentInvariant(
        service,
        withPipeline({
          ...statement,
          children: [
            owner,
            { ...middle, span: { ...middle.span, end: quotedPipe } },
            last,
          ],
          operators: [
            firstPipe!,
            {
              ...secondPipe!,
              span: { start: quotedPipe, end: quotedPipe + 1 },
            },
          ],
        }),
        "co-mutated operator and preceding argument boundary",
      );
    });

    it("accepts direct, prefixed, continued, CRLF, and mixed provenance controls", async () => {
      const service = await freshRealByteService();
      const controls = [
        ["direct", 'cat <"in>out" <<EOF\nbody\nEOF'],
        ["prefixed", 'env FOO=bar cat <"in>out" <<EOF\nbody\nEOF'],
        ["compound", "cd /tmp && python3 - <<EOF\nbody\nEOF"],
        ["continued", 'cat <"in>out" \\\n<<EOF\nbody\nEOF'],
        ["CRLF", 'cat <"in>out" <<EOF\r\nbody\r\nEOF'],
        ["mixed", 'cat <"in>out" 1>2 <<EOF\r\nbody\nEOF'],
        ["leading trivia", "# leading trivia\ncat <<EOF >out.py\nbody\nEOF"],
        ["file/file", "cat >out.py 2>err.log"],
        ["file/here-string", "cat <<EOF >out.py <<<input\nbody\nEOF"],
        [
          "multiple nested header redirects",
          "cat <<EOF >out.py 2>err.log\nbody\nEOF",
        ],
        ["prefix redirect", ">out.py cat <<EOF\nbody\nEOF"],
        [
          "horizontal whitespace",
          "cat > \tout.py 2> \terr.log << EOF\nbody\nEOF",
        ],
        ["LF operator payload continuation", "cat >\\\nout.py"],
        ["CRLF operator payload continuation", "cat >\\\r\nout.py"],
        ["heredoc followed by output redirect", "cat <<EOF >out.py\nbody\nEOF"],
      ] as const;

      for (const [label, source] of controls) {
        const document = await loadRealDocument(service, source);
        expect(() => {
          service.assertValidParsedShellDocument(document);
        }, label).not.toThrow();
      }
    });

    it("rejects a file redirect payload transplanted from a later redirect", async () => {
      const service = await freshRealByteService();
      const source = "cat >out.py 2>err.log <<EOF\nprint(1)\nEOF";
      const document = await loadRealDocument(service, source);
      const [firstRedirect, secondRedirect] = document.redirects;
      if (
        firstRedirect?.kind !== "file" ||
        secondRedirect?.kind !== "file" ||
        firstRedirect.destination === null ||
        secondRedirect.destination === null
      )
        throw new Error("test paired file redirects are incomplete");
      const secondDestination = secondRedirect.destination;

      expectParsedShellDocumentInvariant(
        service,
        {
          ...document,
          redirects: document.redirects.map((redirect) =>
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
        },
        "file redirect payload from its later sibling",
      );
    });

    it("rejects co-mutated redirected-statement and heredoc header starts", async () => {
      const service = await freshRealByteService();
      const source =
        "mkdir -p output\n# neighboring trivia\ncat >out.py <<EOF\nprint(1)\nEOF";
      const document = await loadRealDocument(service, source);
      const [firstUnit, secondUnit] = document.program.children;
      const heredoc = document.redirects.find(
        (redirect) => redirect.kind === "heredoc",
      );
      const commentStart = source.indexOf("# neighboring trivia");
      if (
        document.program.children.length !== 2 ||
        firstUnit?.kind !== "command" ||
        secondUnit?.kind !== "redirected_statement" ||
        heredoc === undefined ||
        commentStart < 0 ||
        secondUnit.span.start <= commentStart ||
        heredoc.headerSpan.start <= commentStart
      )
        throw new Error("test redirected statement header is incomplete");

      expectParsedShellDocumentInvariant(
        service,
        {
          ...document,
          program: {
            ...document.program,
            children: [
              firstUnit,
              {
                ...secondUnit,
                span: { ...secondUnit.span, start: commentStart },
              },
            ],
          },
          redirects: document.redirects.map((redirect) =>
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
        },
        "co-mutated redirected statement and heredoc header starts",
      );
    });

    it("rejects redirect component transplants and heredoc header anchor changes", async () => {
      const service = await freshRealByteService();
      const quotedDestination = await loadRealDocument(
        service,
        'cat <"in>out" <<EOF\nbody\nEOF',
      );
      const quotedRedirect = quotedDestination.redirects[0];
      if (
        quotedRedirect?.kind !== "file" ||
        quotedRedirect.destination?.kind !== "literal"
      )
        throw new Error("test quoted redirect is incomplete");
      const quotedOperatorStart = quotedDestination.source.indexOf(
        ">",
        quotedRedirect.destination.rawSpan.start,
      );
      if (quotedOperatorStart < quotedRedirect.destination.rawSpan.start)
        throw new Error("test quoted destination operator is missing");
      expectParsedShellDocumentInvariant(
        service,
        {
          ...quotedDestination,
          redirects: quotedDestination.redirects.map((redirect) =>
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
        },
        "operator transplanted inside quoted destination",
      );

      const descriptorDestination = await loadRealDocument(
        service,
        "cat 1>2 <<EOF\nbody\nEOF",
      );
      const descriptorRedirect = descriptorDestination.redirects[0];
      if (descriptorRedirect?.kind !== "file")
        throw new Error("test descriptor redirect is incomplete");
      const { descriptor, destination } = descriptorRedirect;
      if (descriptor?.kind !== "number" || destination?.kind !== "literal")
        throw new Error("test descriptor redirect is incomplete");
      expect(destination.value).toBe("2");
      expect(descriptor.value).toBe("1");
      expectParsedShellDocumentInvariant(
        service,
        {
          ...descriptorDestination,
          redirects: descriptorDestination.redirects.map((redirect) =>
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
        },
        "destination transplanted from descriptor word",
      );

      const headerCases = [
        {
          label: "compound header shrunk to python3",
          source: "cd /tmp && python3 - <<EOF\nbody\nEOF",
          headerStart: (source: string) => source.indexOf("python3"),
        },
        {
          label: "second-command cat header widened to mkdir",
          source: "mkdir output\ncat <<EOF\nbody\nEOF",
          headerStart: (source: string) => source.indexOf("mkdir"),
        },
        {
          label: "direct cat header shrunk to the heredoc operator",
          source: "cat <<EOF\nbody\nEOF",
          headerStart: (source: string) => source.indexOf("<<"),
        },
      ] as const;
      for (const testCase of headerCases) {
        const document = await loadRealDocument(service, testCase.source);
        const heredoc = document.redirects.find(
          (redirect) => redirect.kind === "heredoc",
        );
        if (heredoc === undefined)
          throw new Error("test heredoc redirect is missing");
        const headerStart = testCase.headerStart(testCase.source);
        if (headerStart < 0 || heredoc.headerSpan.start === headerStart)
          throw new Error("test heredoc anchor is incomplete");
        expectParsedShellDocumentInvariant(
          service,
          {
            ...document,
            redirects: document.redirects.map((redirect) =>
              redirect.id === heredoc.id
                ? {
                    ...heredoc,
                    headerSpan: { ...heredoc.headerSpan, start: headerStart },
                  }
                : redirect,
            ),
          },
          testCase.label,
        );
      }
    });
  });

  it("matches every independently authored corpus row and its exact-source cache result", async () => {
    expect(shellParserCorpus).toHaveLength(24);
    const { service, treeSitter, assetRuntime } = await freshShellParser();
    const loadRuntime = vi.fn(installedTreeSitterBytes.loadRuntime);
    const loadLanguage = vi.fn(installedTreeSitterBytes.loadLanguage);
    const parse = vi.spyOn(treeSitter.Parser.prototype, "parse");
    assetRuntime.configureTreeSitterAssets({
      kind: "bytes",
      loadRuntime,
      loadLanguage,
    });

    for (const fixture of shellParserCorpus) {
      const result = await service.loadParsedShellDocument(fixture.source);
      expectCorpusCase(result, fixture);
      expect(service.getCachedParsedShellDocument(fixture.source)).toBe(result);
      const parseCount = parse.mock.calls.length;
      expect(await service.loadParsedShellDocument(fixture.source)).toBe(
        result,
      );
      expect(parse.mock.calls.length).toBe(parseCount);
    }
  });

  it.each(nestedShellParserDocuments)(
    "parses the wrapper payload independently: $source",
    async (expected) => {
      const service = await freshRealByteService();
      expectDocument(
        await loadRealDocument(service, expected.source),
        expected,
      );
    },
  );
});
