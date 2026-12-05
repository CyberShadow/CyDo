import { assert, beforeAll, expect, it } from "vitest";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import { shellArgumentWords } from "./shellFdTable";
import { loadParsedShellDocument } from "./shellParser";
import { literalOutput } from "./shellStreamModel";
import {
  prepareEmbedProjection,
  type SourceProjection,
  type SourceSpan,
} from "./sourceTree";
import { configureTreeSitterAssets } from "./treeSitterRuntime";

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

async function parseCommand(source: string) {
  const parsed = await loadParsedShellDocument(source);
  assert(parsed.ok);
  expect(parsed.document.commands).toHaveLength(1);
  return { document: parsed.document, command: parsed.document.commands[0]! };
}

async function recipe(source: string) {
  const { document, command } = await parseCommand(source);
  return literalOutput(document, command.id);
}

function projectOffsets(
  text: string,
  projection: SourceProjection & { span: SourceSpan },
) {
  const prepare = prepareEmbedProjection({
    kind: "embed",
    span: projection.span,
    projection,
    content: { language: "text", text, segments: [] },
  });
  assert(prepare);
  const project = prepare();
  return Array.from({ length: text.length + 1 }, (_, offset) =>
    project(offset),
  );
}

const generatedNewline = { kind: "generated", text: "\n" };

it.each([
  ["echo a b", "a b", true],
  ["echo -n a", "a", false],
  ["echo -E a", "a", true],
  ["echo -nE a", "a", false],
  ["echo --- a", "--- a", true],
  ["echo -x", "-x", true],
  ["echo a -n", "a -n", true],
  ["echo a -", "a -", true],
])(
  "models the authored text and newline of %s",
  async (source, text, newline) => {
    const start = source.length - text.length;
    expect(await recipe(source)).toEqual([
      {
        kind: "authored",
        text,
        construct: "echo-arguments",
        rawEnd: source.length,
        projection: {
          span: { start, end: source.length },
          points: [
            { child: 0, parent: 0 },
            { child: text.length, parent: text.length },
          ],
        },
      },
      ...(newline ? [generatedNewline] : []),
    ]);
  },
);

it("models bare echo as a generated newline", async () => {
  expect(await recipe("echo")).toEqual([generatedNewline]);
});

it.each([
  ["echo 'ab' c", "ab c", "' "],
  ["echo a 'bc'", "a bc", " '"],
  ["echo 'a b' c", "a b c", "' "],
  [`echo 'a'   "b"`, "a b", `'   "`],
  ["echo a\tb", "a b", "\t"],
  ["echo a'b'c d", "abc d", " "],
])("projects words and their separator in %s", async (source, decoded, gap) => {
  const { document, command } = await parseCommand(source);
  const [part] = literalOutput(document, command.id) ?? [];
  assert(part?.kind === "authored" && part.projection);
  expect(part.text).toBe(decoded);
  expect(part.rawEnd).toBe(source.length);

  const words = shellArgumentWords(command.arguments, []);
  expect(words).toHaveLength(2);
  const [first, second] = words;
  assert(first?.kind === "literal" && "projection" in first);
  assert(second?.kind === "literal" && "projection" in second);

  const offsets = projectOffsets(part.text, part.projection);
  const separator = first.value.length;
  const gapStart = offsets[separator];
  const gapEnd = offsets[separator + 1];
  assert(gapStart != null && gapEnd != null);
  expect(source.slice(gapStart, gapEnd)).toBe(gap);
  expect(offsets.slice(0, separator + 1)).toEqual(
    projectOffsets(first.value, first.projection),
  );
  expect(offsets.slice(separator + 1)).toEqual(
    projectOffsets(second.value, second.projection),
  );
});

it("leaves echo output unprojected when a redirect separates its words", async () => {
  expect(await recipe("echo a >f b")).toEqual([
    {
      kind: "authored",
      text: "a b",
      construct: "echo-arguments",
      rawEnd: 11,
      projection: null,
    },
    generatedNewline,
  ]);
});

it("projects every offset of a quoted printf format with a tab escape", async () => {
  const [part] = (await recipe("printf 'a\\tb'")) ?? [];
  assert(part?.kind === "authored" && part.projection);
  expect(part.text).toBe("a\tb");
  expect(projectOffsets(part.text, part.projection)).toEqual([8, 9, 11, 12]);
});

it.each([
  [
    "printf 'a\\tb\\n'",
    "a\\tb\\n",
    "a\tb\n",
    [
      { child: 0, parent: 0 },
      { child: 1, parent: 1 },
      { child: 2, parent: 3 },
      { child: 3, parent: 4 },
      { child: 4, parent: 6 },
    ],
  ],
  [
    "printf -- 'x'",
    "x",
    "x",
    [
      { child: 0, parent: 0 },
      { child: 1, parent: 1 },
    ],
  ],
] as const)(
  "projects the decoded format of %s",
  async (source, raw, text, points) => {
    const start = source.indexOf("'") + 1;
    expect(await recipe(source)).toEqual([
      {
        kind: "authored",
        text,
        construct: "printf-format",
        rawEnd: source.length,
        projection: { span: { start, end: start + raw.length }, points },
      },
    ]);
  },
);

it("projects every offset of each quoted and unquoted printf %s argument", async () => {
  const [first, firstNewline, second, secondNewline] =
    (await recipe("printf '%s\\n' 'x y' z")) ?? [];
  assert(first?.kind === "authored" && first.projection);
  assert(second?.kind === "authored" && second.projection);
  expect(first.text).toBe("x y");
  expect(first.rawEnd).toBe(19);
  expect(projectOffsets(first.text, first.projection)).toEqual([
    15, 16, 17, 18,
  ]);
  expect(second.text).toBe("z");
  expect(second.rawEnd).toBe(21);
  expect(projectOffsets(second.text, second.projection)).toEqual([20, 21]);
  expect([firstNewline, secondNewline]).toEqual([
    generatedNewline,
    generatedNewline,
  ]);
});

function printfArgument(text: string, start: number) {
  return {
    kind: "authored",
    text,
    construct: "printf-argument",
    rawEnd: start + text.length,
    projection: {
      span: { start, end: start + text.length },
      points: [
        { child: 0, parent: 0 },
        { child: text.length, parent: text.length },
      ],
    },
  };
}

it.each([
  [
    "printf '%s\\n' a b",
    [
      printfArgument("a", 14),
      generatedNewline,
      printfArgument("b", 16),
      generatedNewline,
    ],
  ],
  ["printf '%s' a", [printfArgument("a", 12)]],
])(
  "models the authored arguments and newlines of %s",
  async (source, parts) => {
    expect(await recipe(source)).toEqual(parts);
  },
);

it.each([
  "echo -e a",
  "echo -ne a",
  "echo 'a\\nb'",
  "echo - a",
  "echo -n - a",
  "echo -E - a",
  "echo -nE - a",
  "/bin/echo a",
  "/usr/bin/printf x",
  "printf -v v x",
  "printf '%d' 1",
  "printf '%s %s' a",
])("has no literal recipe for %s", async (source) => {
  expect(await recipe(source)).toBeNull();
});
