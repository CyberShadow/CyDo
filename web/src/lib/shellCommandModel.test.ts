import { shellArgumentWords } from "./shellFdTable";
import { toolOutput } from "./contentFlow";
import {
  ownsWholeCommand,
  shellInvocations,
  stdinConsumerSinks,
} from "./shellCommandModel";
import type { StreamSink } from "./contentFlow";
import { analyzeShellDocument, hasProgramStdinBlock } from "./shellSourceTree";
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
  const payloads = [
    ...shellInvocations(document)
      .filter(
        ({ commandId }) => document.commands[commandId]!.span.start < before,
      )
      .map(({ payload }) => payload.text),
    ...document.redirects.flatMap((redirect) => {
      if (
        redirect.kind !== "heredoc" ||
        document.commands[redirect.ownerId]!.span.start >= before ||
        !stdinConsumerSinks(document, redirect.ownerId).some(
          (sink) => sink.kind === "program" && sink.channel === "stdin",
        )
      )
        return [];
      const { start, end } = redirect.contentSpan;
      return [document.source.slice(start, end)];
    }),
  ];
  return payloads.flatMap((text) => {
    const match = text.match(/^echo (\d+)$|\bprint\((\d+)\)/);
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

const pythonStdin = {
  kind: "program",
  language: "python",
  channel: "stdin",
  output: toolOutput,
} as const;
const unknown = { kind: "unknown" } as const;

it("routes the literal heredoc body through an env-prefixed interpreter", async () => {
  const body = 'print("$HOME")';
  const source = `env "FOO=bar baz" BAR=two python3 -u - <<'EOF'\n${body}\nEOF`;
  const document = await loadDocument(source);
  const [heredoc] = document.redirects;
  if (heredoc?.kind !== "heredoc") throw new Error("expected a heredoc");
  expect(shellInvocations(document)).toEqual([]);
  expect(stdinConsumerSinks(document, heredoc.ownerId)).toEqual([pythonStdin]);
  const { start, end } = heredoc.contentSpan;
  expect(source.slice(start, end)).toBe(body);
});

it("keeps a heredoc off fd 0 out of the interpreter's stdin", async () => {
  const document = await loadDocument("python3 2<<'PY'\nprint(1)\nPY");
  expect(analyzeShellDocument(document, toolOutput).sources).toMatchObject([
    { value: { text: "print(1)" }, sinks: [unknown] },
  ]);
});

it.each([
  "env -i python3 -",
  "env FOO=bar -- python3 -",
  'env FOO="$x" python3 -',
  "env FOO=1",
  "env FOO=1 mystic -",
])("treats stdin as unknown for %s", async (header) => {
  const document = await loadDocument(header + " <<EOF\nx\nEOF");
  expect(stdinConsumerSinks(document, document.commands[0]!.id)).toEqual([
    unknown,
  ]);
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
  ["python3 <<PY", pythonStdin],
  ["python3 '-' <<PY", pythonStdin],
  ['python3 "-" <<PY', pythonStdin],
  ["python3 - <<PY", pythonStdin],
  ["python3 -u - <<PY", pythonStdin],
  ["python3 <<PY echo a b", unknown],
  ["python3 script.py <<PY", unknown],
] as const)(
  "classifies the heredoc stdin consumer for %s",
  async (header, sink) => {
    const document = await loadDocument(header + "\nprint(1)\nPY");
    expect(
      analyzeShellDocument(document, toolOutput).sources[0]?.sinks,
    ).toEqual([sink]);
  },
);

const note = { kind: "file", path: "note.md", mode: "overwrite" } as const;
const output = { kind: "tool-output" } as const;

it.each([
  [
    "python3 -u >out.json",
    [
      {
        ...pythonStdin,
        output: { ...toolOutput, stdout: { ...note, path: "out.json" } },
      },
    ],
  ],
  [
    "bash -",
    [
      {
        kind: "program",
        language: "bash",
        channel: "stdin",
        output: toolOutput,
      },
    ],
  ],
  [
    "node",
    [
      {
        kind: "program",
        language: "javascript",
        channel: "stdin",
        output: toolOutput,
      },
    ],
  ],
  ["node -u", [unknown]],
  // Like python3 - a b, the arguments after the stdin script marker are script argv.
  [
    "python3 - -u",
    [
      {
        kind: "program",
        language: "python",
        channel: "stdin",
        output: toolOutput,
      },
    ],
  ],
  ["cat -", [output]],
  ["cat input >note.md", [unknown]],
  ["cat 2>note.md 1>&2", [note]],
  ["cat 1>&2 2>note.md", [output]],
  ["tee note.md", [note, output]],
  [
    "tee -a note.md other.md >/dev/null",
    [
      { ...note, mode: "append" },
      { kind: "file", path: "other.md", mode: "append" },
      { kind: "discard" },
    ],
  ],
  ["tee note.md >other.md", [note, { ...note, path: "other.md" }]],
  ['tee note.md "$TARGET"', [note, unknown, output]],
  ["tee --unknown note.md", [unknown]],
  ["mystic >note.md", [unknown]],
  ['"$COMMAND" >note.md', [unknown]],
] satisfies [string, readonly StreamSink[]][])(
  "routes bytes arriving on stdin for %s",
  async (source, sinks) => {
    const document = await loadDocument(source + " <<EOF\nbody\nEOF");
    expect(
      analyzeShellDocument(document, toolOutput).sources[0]?.sinks,
    ).toEqual(sinks);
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
  ["python3 -u <<EOF <in >out.json", { kind: "unknown" }],
  ["env X=1 2147483648<input python3 <<EOF", { kind: "unknown" }],
  [
    "python3 <<EOF <&0",
    {
      kind: "program",
      language: "python",
      channel: "stdin",
      output: toolOutput,
    },
  ],
  [
    "python3 2<<EOF <&2",
    {
      kind: "program",
      language: "python",
      channel: "stdin",
      output: { ...toolOutput, stderr: unknown },
    },
  ],
  [
    "python3 <<EOF 3<&0 <&3",
    {
      kind: "program",
      language: "python",
      channel: "stdin",
      output: toolOutput,
    },
  ],
  [
    "sqlite3 db <<'EOF'",
    { kind: "program", language: "sql", channel: "stdin", output: toolOutput },
  ],
  ["sqlite3 db 'x' <<EOF", unknown],
  [
    "psql -f - <<EOF",
    { kind: "program", language: "sql", channel: "stdin", output: toolOutput },
  ],
  ["psql -c x <<EOF", unknown],
  [
    "python3 -I - <<EOF",
    {
      kind: "program",
      language: "python",
      channel: "stdin",
      output: toolOutput,
    },
  ],
  ["jq -n <<EOF", unknown],
  ["Rscript <<EOF", unknown],
  [
    "awk -f - <<EOF",
    { kind: "program", language: "awk", channel: "stdin", output: toolOutput },
  ],
  [
    "nix-instantiate --eval - <<EOF",
    { kind: "program", language: "nix", channel: "stdin", output: toolOutput },
  ],
])("routes the published heredoc for %s", async (header, sink) => {
  const document = await loadDocument(header + "\nprint(7)\nEOF");
  const flow = analyzeShellDocument(document, toolOutput);
  expect(flow.sources[0]?.sinks).toEqual([sink]);
  expect(hasProgramStdinBlock(flow)).toBe(sink.kind === "program");
});

it.each([
  "bash -c 'echo 7' 2147483648>out",
  "env X=1 2147483648<input python3 -c 'print(7)'",
])("counts recovered operands in the inline argv for %s", async (source) => {
  const document = await loadDocument(source);
  expect(shellInvocations(document)).toEqual([]);
});

it.each([false, true])(
  "routes a 10,000-stage pipeline (header %s)",
  async (header) => {
    const stages = "cat | ".repeat(10_000) + "python3";
    const source = header ? `cat <<EOF | ${stages}\nx\nEOF` : stages;
    const document = await loadDocument(source);
    const sinks = header
      ? analyzeShellDocument(document, toolOutput).sources[0]?.sinks
      : stdinConsumerSinks(document, 0);
    expect(sinks).toEqual([pythonStdin]);
  },
);

it.each(["/dev/stdout", "/dev/fd/1"])(
  "routes tee heredoc copies through %s to the redirected stdout file",
  async (alias) => {
    const document = await loadDocument(
      `tee ${alias} >out.md 2>/dev/null <<EOF\nx\nEOF`,
    );
    const file = { kind: "file", path: "out.md", mode: "overwrite" };
    expect(
      analyzeShellDocument(document, toolOutput).sources[0]?.sinks,
    ).toEqual([file, file]);
  },
);

it.each(["/dev/stderr", "/dev/fd/2"])(
  "routes tee heredoc copies through %s to the redirected stderr file",
  async (alias) => {
    const document = await loadDocument(
      `tee ${alias} >/dev/null 2>err.md <<EOF\nx\nEOF`,
    );
    expect(
      analyzeShellDocument(document, toolOutput).sources[0]?.sinks,
    ).toEqual([
      { kind: "file", path: "err.md", mode: "overwrite" },
      { kind: "discard" },
    ]);
  },
);

it("routes a tee heredoc through the stdout alias into a downstream program", async () => {
  const document = await loadDocument("tee /dev/fd/1 <<EOF | python3\nx\nEOF");
  expect(analyzeShellDocument(document, toolOutput).sources[0]?.sinks).toEqual([
    pythonStdin,
  ]);
});

it("gives a tee heredoc with an unsupported device an unknown sink", async () => {
  const document = await loadDocument("tee /dev/tty <<EOF\nx\nEOF");
  expect(analyzeShellDocument(document, toolOutput).sources[0]?.sinks).toEqual([
    unknown,
  ]);
});

it("routes a heredoc piped through tee with a relative device to an unknown sink", async () => {
  const document = await loadDocument(
    "cat <<EOF | tee dev/stdout | cat\nx\nEOF",
  );
  expect(analyzeShellDocument(document, toolOutput).sources[0]?.sinks).toEqual([
    unknown,
  ]);
});

it("keeps the Python program before a recovered trailing operand", async () => {
  const document = await loadDocument("python3 -c 'print(7)' 2147483648>out");
  const command = document.commands[0]!;
  const redirects = command.redirectIds.map((id) => document.redirects[id]!);
  expect(shellArgumentWords(command.arguments, redirects)).toMatchObject([
    { value: "-c" },
    { value: "print(7)" },
    { value: "2147483648" },
  ]);
  expect(shellInvocations(document)).toMatchObject([
    { payload: { text: "print(7)" }, payloadArgumentIndex: 1 },
  ]);
});
