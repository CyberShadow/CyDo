import { analyzeShellDocument, hasProgramStdinBlock } from "./shellSourceTree";
import { ownsWholeCommand, shellInvocations } from "./shellCommandModel";
import { beforeAll, expect, it } from "vitest";
import {
  loadParsedShellDocument,
  type ParsedShellDocument,
} from "./shellParser";
import { configureTreeSitterAssets } from "./treeSitterRuntime";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

const bash = (id: number) => `bash -c 'echo ${id}'`;
const python = "bash -c 'python3 - <<PY\nprint(7)\nPY'";
const quote = (source: string) => "'" + source.replaceAll("'", "'\"'\"'") + "'";
const heredocBody = "\ntext || true |& cat; false &\nEOF";

function documentMarkers(document: ParsedShellDocument, before: number) {
  return shellInvocations(document)
    .filter(
      (invocation) =>
        document.commands[invocation.commandId]!.span.start < before,
    )
    .flatMap(({ payload }) => {
      const match = payload.text.match(/^echo (\d+)$|\bprint\((\d+)\)/);
      return match ? [Number(match[1] ?? match[2])] : [];
    });
}

async function markers(source: string, before = Number.POSITIVE_INFINITY) {
  const parsed = await loadParsedShellDocument(source);
  if (!parsed.ok) throw new Error(JSON.stringify({ source, parsed }));
  return documentMarkers(parsed.document, before);
}

type Pair = [prefix: string, tail: string, retained: number[]];
const cases: Pair[] = [
  [`${bash(1)} |& ${bash(2)} | cat`, "", []],
  [`${bash(1)} | ${bash(2)} | cat`, " || true", []],
  [`${bash(1)} && cat >x`, " |& true", [1]],
  [`${bash(1)} >/tmp/one && ${bash(2)} >/tmp/two |& cat`, " && true", [1]],
  [`${python} | cat`, " |& true && true", []],
  [`${python} | cat`, " | true || true && true", []],
  [`${bash(1)} && ${bash(2)} || ${bash(3)} && ${bash(4)} | cat`, "", [4]],
  [`${bash(1)} && cat`, ` || ${bash(3)} && ${bash(4)}`, []],
  [`${bash(1)} | cat`, " | true", [1]],
  [`${bash(1)} && cat`, " && true", [1]],
  [`${bash(1)}; cat`, " || true", [1]],
  [`${bash(1)}\ncat`, " || true", [1]],
  [`${bash(1)} & cat`, " && true", []],
  [`${bash(1)} && ${bash(2)} & ${bash(3)} | cat`, " && true", [3]],
  [`${bash(1)} && cat`, " || true |& cat", []],
  [`${bash(1)} | cat`, " && true |& cat", [1]],
  [`${bash(1)} | cat`, " | cat |& true >out", []],
  [`${bash(1)} | cat`, " | cat || true >out", []],
  [`${bash(1)} && cat`, " | cat |& true >out && true", [1]],
  [`${bash(1)} | cat`, " | cat >o || true", []],
  [`${bash(1)} && cat`, " | cat >o && true |& cat", [1]],
  [`${bash(1)} | cat`, " | cat >o | cat && true |& cat", [1]],
  [`${bash(1)} | cat`, " | echo '|| |& ; &'", [1]],
  [`${bash(1)} | cat`, " | true # || true", [1]],
  [`${bash(1)} | cat`, " | echo $(false || true)", [1]],
  [`${bash(1)} | cat`, " | (false || true)", [1]],
  [`${bash(1)} | cat`, " && { echo x |& cat; }", [1]],
  [`${bash(1)} | (false || true) | cat`, "", [1]],
  [`${bash(1)} | { echo x |& cat; } | cat`, "", [1]],
  [`${bash(1)} | echo '|| |& ; &' | cat`, "", [1]],
  [`${bash(1)} | echo $(false || true) | cat`, "", [1]],
  [`${bash(1)} | echo x | # || false\ncat`, "", [1]],
];

for (const stages of [2, 3, 4]) {
  for (let boundary = 1; boundary < stages; boundary++) {
    for (const operator of ["||", "|&"]) {
      for (let redirected = 0; redirected < stages; redirected++) {
        const commands = Array.from(
          { length: stages },
          (_, i) =>
            (i < boundary ? bash(i + 2) : "cat") +
            (i === redirected ? " >file" : ""),
        );
        cases.push([
          bash(1) + " && " + commands.slice(0, boundary).join(" | "),
          " " +
            operator +
            " " +
            commands.slice(boundary).join(" | ") +
            " && true",
          operator === "|&" ? [1] : [],
        ]);
      }
    }
  }
}

it.each(cases)(
  "agrees on invocation scope for %s <header>%s",
  async (prefix, tail, retained) => {
    expect(await markers(prefix + tail, prefix.length)).toEqual(retained);
    expect(
      await markers(prefix + " <<EOF" + tail + heredocBody, prefix.length),
    ).toEqual(retained);
  },
);

it("discovers only the pipeline after the final AND in an OR prefix", async () => {
  const source = `${bash(1)} && ${bash(2)} || ${bash(3)} && ${bash(4)}`;
  expect(await markers(source)).toEqual([4]);
});

it.each([
  [" && cat |& true", [7]],
  [" || cat | true", []],
] as const)(
  "handles a pipeline in the heredoc right field after %s",
  async (tail, retained) => {
    expect(await markers("python3 - <<PY" + tail + "\nprint(7)\nPY")).toEqual(
      retained,
    );
  },
);

it.each(["bash -c", "zsh -lc"])(
  "applies the same scope in a %s payload",
  async (wrapper) => {
    for (const [prefix, tail, retained] of cases) {
      for (const header of [false, true]) {
        const body = header
          ? prefix + " <<EOF" + tail + heredocBody
          : prefix + tail;
        const parsed = await loadParsedShellDocument(
          wrapper + " " + quote(body),
        );
        if (!parsed.ok) throw new Error(JSON.stringify(parsed));
        const [invocation] = shellInvocations(parsed.document);
        expect(invocation?.payload.text).toBe(body);
        expect(
          await markers(invocation!.payload.text, prefix.length),
          body,
        ).toEqual(retained);
      }
    }
  },
);

async function loadDocument(source: string) {
  const parsed = await loadParsedShellDocument(source);
  if (!parsed.ok) throw new Error(`${source}: ${parsed.reason}`);
  return parsed.document;
}

it("decodes env assignments before resolving the interpreter", async () => {
  const document = await loadDocument(
    'env "FOO=bar baz" BAR=two python3 -u - <<EOF\nx\nEOF',
  );
  expect(shellInvocations(document)).toMatchObject([
    {
      kind: "heredoc",
      prefix: {
        kind: "env",
        assignments: [
          { argumentIndex: 0, name: "FOO", value: "bar baz" },
          { argumentIndex: 1, name: "BAR", value: "two" },
        ],
      },
      interpreter: {
        location: { kind: "argument", index: 2 },
        basename: "python3",
      },
      optionArgumentIndices: [3],
      stdinArgumentIndex: 4,
    },
  ]);
});

it.each([
  "env -i python3 -",
  "env FOO=bar -- python3 -",
  'env FOO="$x" python3 -',
  "env FOO=1",
  "env FOO=1 mystic -",
])("does not discover interpreter stdin for %s", async (header) => {
  expect(
    shellInvocations(await loadDocument(header + " <<EOF\nx\nEOF")),
  ).toEqual([]);
});

it.each([
  ["python3 -c 'print(1)'", "python", "print(1)", "single"],
  ['python -c "print(1)"', "python", "print(1)", "double"],
  ["node -e 'hello()'", "javascript", "hello()", "single"],
  ["zsh -lc cat", "bash", "cat", "projected"],
  ["zsh -lc 'cat README.md''x'", "bash", "cat README.mdx", "projected"],
  ["zsh -lc 'printf '\\''hi'\\'''", "bash", "printf 'hi'", "single"],
  ["zsh -lc \"cat\"'suffix'", "bash", "catsuffix", "projected"],
  ["bash -cl 'echo hi'", "bash", "echo hi", "single"],
  ['zsh -lc ""', "bash", "", "double"],
])(
  "discovers an inline invocation for %s",
  async (source, language, text, quoteKind) => {
    expect(shellInvocations(await loadDocument(source))).toMatchObject([
      {
        kind: "inline",
        flagArgumentIndex: 0,
        payloadArgumentIndex: 1,
        interpreter: { language },
        payload: { text, quoteKind },
      },
    ]);
  },
);

it.each([
  "python3 script.py",
  "python3 -e 'print(1)'",
  "node -c 'hello()'",
  "bash -c",
  'bash -c "$code"',
  "bash -c 'cat README.md' >out unexpected",
])("leaves %s outside the inline model", async (source) => {
  expect(shellInvocations(await loadDocument(source))).toEqual([]);
});

it.each([
  ["python3 <<PY", null, []],
  ["python3 '-' <<PY", 0, []],
  ['python3 "-" <<PY', 0, []],
  ["python3 - <<PY", 0, []],
  ["python3 -u - <<PY", 1, [0]],
  ["python3 <<PY <&0", null, []],
] as const)(
  "discovers Python stdin for %s",
  async (header, stdinArgumentIndex, optionArgumentIndices) => {
    expect(
      shellInvocations(await loadDocument(header + "\nprint(1)\nPY")),
    ).toMatchObject([
      {
        kind: "heredoc",
        interpreter: { language: "python" },
        payload: { text: "print(1)" },
        stdinArgumentIndex,
        optionArgumentIndices,
      },
    ]);
  },
);

it.each(["python3 <<PY echo a b", "python3 script.py <<PY"])(
  "does not discover Python stdin for %s",
  async (header) => {
    expect(
      shellInvocations(await loadDocument(header + "\nprint(1)\nPY")),
    ).toEqual([]);
  },
);

it.each(["&", ";;"])("suppresses the wrapper before %s", async (boundary) => {
  expect(await markers(`${bash(1)} ${boundary} ${bash(2)}`)).toEqual([2]);
});

it.each([
  ["zsh -lc 'cat README.md'", true],
  ["env FOO=1 zsh -lc 'cat README.md'", true],
  ["zsh -lc 'cat README.md' 2>/dev/null", true],
  ["bash -c 'if'", true],
  ["python3 -c 'print(1)'", false],
  ["cd /tmp && zsh -lc 'cat README.md'", false],
  ["zsh -lc 'cat README.md' | cat", false],
  ["zsh -lc 'cat README.md';", false],
  [">prefix zsh -lc 'cat README.md'", false],
] as const)(
  "checks structural whole-command ownership for %s",
  async (source, expected) => {
    const document = await loadDocument(source);
    const [invocation] = shellInvocations(document);
    if (invocation?.kind !== "inline")
      throw new Error("expected an inline invocation");
    expect(ownsWholeCommand(document, invocation)).toBe(expected);
  },
);

it.each([
  ["python3 2147483648<<EOF", { kind: "unknown" }],
  ["python3 2147483648>out.md <<EOF", { kind: "unknown" }],
  ["env X=1 2147483648<input python3 <<EOF", { kind: "unknown" }],
  [
    "python3 <<EOF <&0",
    { kind: "program", language: "python", channel: "stdin" },
  ],
  [
    "python3 2<<EOF <&2",
    { kind: "program", language: "python", channel: "stdin" },
  ],
  [
    "python3 <<EOF 3<&0 <&3",
    { kind: "program", language: "python", channel: "stdin" },
  ],
])("routes the published heredoc for %s", async (header, sink) => {
  const document = await loadDocument(header + "\nprint(7)\nEOF");
  const flow = analyzeShellDocument(document);
  expect(flow.sources[0]?.sinks).toEqual([sink]);
  expect(hasProgramStdinBlock(flow)).toBe(sink.kind === "program");
});

it.each([
  "python3 -c 'print(7)' 2147483648>out",
  "env X=1 2147483648<input python3 -c 'print(7)'",
])("counts recovered operands in the inline argv for %s", async (source) => {
  const document = await loadDocument(source);
  expect(shellInvocations(document)).toEqual([]);
});
