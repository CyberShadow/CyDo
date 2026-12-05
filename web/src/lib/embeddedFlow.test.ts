import {
  captureShellFixtures,
  expectSourceBounds,
} from "../test-support/shellPrefixFixtures";
import { assert, beforeAll, expect, it, vi } from "vitest";
import { Parser } from "web-tree-sitter";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import {
  toolProgram,
  childProgram,
  analyzeEmbedded as loadEmbedded,
  getCachedEmbeddedAnalysis,
  pendingProgramSources,
} from "./embeddedFlow";
import { buildFlowSourceTree, toolOutput, unknownOutput } from "./contentFlow";
import * as codeModeFlow from "./codeModeFlow";
import * as shellParser from "./shellParser";
import { prepareEmbedProjection } from "./sourceTree";
import { buildSourceRenderPieces } from "./sourceTreeRenderPlan";
import { hasProgramStdinBlock } from "./shellSourceTree";
import * as shellTailRepair from "./shellTailRepair";
import { configureTreeSitterAssets } from "./treeSitterRuntime";
import * as treeSitterTree from "./treeSitterTree";

const captureShellFixture = captureShellFixtures("embeddedFlow");
const analyzeEmbedded: typeof loadEmbedded = (program, text, mode) => {
  if (program.language === "bash") captureShellFixture(text);
  return loadEmbedded(program, text, mode);
};

const loadShellFixture: typeof shellParser.loadParsedShellDocument = (
  source,
) => {
  captureShellFixture(source);
  return shellParser.loadParsedShellDocument(source);
};

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

const markdown = "## Section\n\n- List item 1\n";
const pythonScript = `p = 'plan.md'; s = open(p).read()
note = """
${markdown}"""
i = s.index("## Section")
s = s[:i] + note.lstrip("\\n") + "\\n" + s[i:]
open(p, 'w').write(s)`;
const nestedPythonScript = 'open("a.md","w").write("# hi")';
const pythonHeredoc = `python3 - <<'EOF'\n${pythonScript}\nEOF`;
const pythonSource = {
  value: { text: pythonScript },
  child: {
    language: "python",
    text: pythonScript,
    sources: [
      {
        layout: "block",
        value: { text: markdown },
        sinks: [{ kind: "file-fragment", path: "plan.md" }],
      },
      {
        layout: "inline",
        value: { text: "\n" },
        sinks: [{ kind: "file-fragment", path: "plan.md" }],
      },
    ],
  },
};
const bashSource = (command: string) => ({
  value: { text: command },
  child: { language: "bash", sources: [pythonSource] },
});

it.each([
  ["Claude Bash heredoc", pythonHeredoc, pythonSource],
  [
    "Python -c argument",
    `python3 -c '${pythonScript.replaceAll("'", "'\\''")}'`,
    pythonSource,
  ],
  [
    "heredoc inside a zsh wrapper",
    `/run/current-system/sw/bin/zsh -lc "${pythonHeredoc
      .replaceAll("\\", "\\\\")
      .replaceAll('"', '\\"')}"`,
    bashSource(pythonHeredoc),
  ],
] as const)(
  "attaches Python analysis in a %s",
  async (_route, command, source) => {
    await expect(
      analyzeEmbedded(toolProgram("bash"), command),
    ).resolves.toMatchObject({
      sources: [source],
    });
  },
);

it.each([
  ["echo 'ls -la' | bash", "echo-arguments", "ls -la", "bash", false],
  ["echo 'print(1)' | python3", "echo-arguments", "print(1)", "python", false],
  [
    "tee /dev/stderr 2>&1 >/dev/null <<EOF | python3\nprint(1)\nEOF",
    "heredoc-body",
    "print(1)",
    "python",
    true,
  ],
  [
    "cat >/dev/fd/1 <<EOF | python3\nprint(1)\nEOF",
    "heredoc-body",
    "print(1)",
    "python",
    false,
  ],
] as const)(
  "attaches stdin analysis for %s",
  async (command, construct, text, language, discards) => {
    const flow = await analyzeEmbedded(toolProgram("bash"), command);
    assert(flow);
    expect(flow.sources).toMatchObject([
      {
        origin: { construct },
        value: { text },
        child: { language, text },
      },
    ]);
    expect(flow.sources[0]!.sinks).toContainEqual({
      kind: "program",
      language,
      channel: "stdin",
      output: toolOutput,
    });
    if (discards)
      expect(flow.sources[0]!.sinks).toContainEqual({ kind: "discard" });
    const tree = buildFlowSourceTree(flow);
    const embed = tree.segments.find((segment) => segment.kind === "embed");
    assert(embed);
    expect(prepareEmbedProjection(embed)).not.toBeNull();
    expect(
      buildSourceRenderPieces(tree)
        .map((piece) => (piece.kind === "rich" ? piece.sourceText : piece.text))
        .join(""),
    ).toBe(command);
  },
);

it.each([
  ["echo 'print(1)' | python3 | head && echo done", "echo-arguments"],
  ["cat <<'EOF' | python3 | tee out.md && ls\nprint(1)\nEOF", "heredoc-body"],
] as const)(
  "routes the producer to Python stdin in %s",
  async (command, construct) => {
    const flow = await analyzeEmbedded(toolProgram("bash"), command);
    const producer = flow?.sources.find(
      (source) => source.origin.construct === construct,
    );
    expect(producer).toMatchObject({
      value: { text: "print(1)" },
      child: { language: "python", text: "print(1)" },
    });
    expect(producer?.sinks).toEqual([
      {
        kind: "program",
        language: "python",
        channel: "stdin",
        output: { ...unknownOutput, stderr: toolOutput.stderr },
      },
    ]);
  },
);

it("keeps piped echo output out of Python's argv analysis", async () => {
  const command = "echo x | python3 -c 'print(1)'";
  const flow = await analyzeEmbedded(toolProgram("bash"), command);
  assert(flow);
  expect(flow.sources).toHaveLength(2);
  const echo = flow.sources.find(
    ({ origin }) => origin.construct === "echo-arguments",
  );
  assert(echo);
  expect(echo.value.text).toBe("x");
  expect(echo.child).toBeNull();
  expect(
    prepareEmbedProjection({
      kind: "embed",
      span: echo.span,
      content: { language: "text", text: echo.value.text, segments: [] },
      projection: echo.value.projection,
    }),
  ).not.toBeNull();

  const tree = buildFlowSourceTree(flow);
  const embeds = tree.segments.filter((segment) => segment.kind === "embed");
  expect(embeds).toMatchObject([
    {
      origin: { construct: "command-wrapper-payload" },
      content: { language: "python", text: "print(1)" },
    },
  ]);
  expect(prepareEmbedProjection(embeds[0]!)).not.toBeNull();
  expect(
    buildSourceRenderPieces(tree)
      .map((piece) => piece.text)
      .join(""),
  ).toBe(command);
});

it("attaches Python analysis inside a Codex cell's Bash child", async () => {
  const cell = `tools.exec_command({cmd: ${JSON.stringify(pythonHeredoc)}})`;
  await expect(
    analyzeEmbedded(toolProgram("codex-code-mode"), cell),
  ).resolves.toMatchObject({
    sources: [bashSource(pythonHeredoc)],
  });
});

it("keeps a plain Python leaf when only the Python grammar fails", async () => {
  vi.resetModules();
  const { configureTreeSitterAssets } = await import("./treeSitterRuntime");
  const { analyzeEmbedded } = await import("./embeddedFlow");
  const loadLanguage = vi.fn<typeof installedTreeSitterBytes.loadLanguage>(
    (grammar) =>
      grammar === "python"
        ? Promise.reject(new Error("Python grammar unavailable"))
        : installedTreeSitterBytes.loadLanguage(grammar),
  );
  configureTreeSitterAssets({ ...installedTreeSitterBytes, loadLanguage });

  const analysis = await analyzeEmbedded(toolProgram("bash"), pythonHeredoc);
  expect(loadLanguage.mock.calls).toEqual([["bash"], ["python"]]);
  expect(analysis).toMatchObject({
    language: "bash",
    sources: [{ value: { text: pythonScript }, child: null }],
  });
  expect(buildFlowSourceTree(analysis!).segments).toContainEqual(
    expect.objectContaining({
      kind: "embed",
      content: {
        language: "python",
        text: pythonScript,
        segments: [
          { kind: "text", span: { start: 0, end: pythonScript.length } },
        ],
      },
    }),
  );
});

it("keeps unresolved exception-group writes as a plain Python leaf", async () => {
  const script = `handle = open("notes.md", "w")
try:
    raise ExceptionGroup("group", [ValueError(), TypeError()])
except* ValueError:
    handle = open("main.rs", "w")
except* TypeError:
    handle.write("witness fragment")
handle.close()`;
  const analysis = await analyzeEmbedded(
    toolProgram("bash"),
    `python3 - <<'PY'\n${script}\nPY`,
  );
  expect(analysis?.sources[0]?.child).toEqual({
    language: "python",
    text: script,
    sources: [],
  });
  expect(buildFlowSourceTree(analysis!).segments).toContainEqual(
    expect.objectContaining({
      kind: "embed",
      content: {
        language: "python",
        text: script,
        segments: [{ kind: "text", span: { start: 0, end: script.length } }],
      },
    }),
  );
});

it("peeks at the cached Python child without parsing it again", async () => {
  const script = 'open("cache.md", "w").write("# Cached")';
  const command = `python3 - <<'PY'\n${script}\nPY`;
  const parse = vi.spyOn(treeSitterTree, "withTreeSitterTree");
  try {
    await loadShellFixture(command);
    expect(
      getCachedEmbeddedAnalysis(toolProgram("python"), script),
    ).toBeUndefined();
    expect(
      getCachedEmbeddedAnalysis(toolProgram("bash"), command),
    ).toBeUndefined();

    const analysis = await analyzeEmbedded(toolProgram("bash"), command);
    const python = getCachedEmbeddedAnalysis(toolProgram("python"), script);
    expect(python).toMatchObject({
      language: "python",
      text: script,
      sources: [{ value: { text: "# Cached" } }],
    });
    expect(analysis?.sources[0]?.child).toBe(python);
    expect(
      getCachedEmbeddedAnalysis(toolProgram("bash"), command)?.sources[0]
        ?.child,
    ).toBe(python);
    expect(
      parse.mock.calls.filter(([grammar]) => grammar === "python"),
    ).toEqual([["python", script, expect.any(Function)]]);
  } finally {
    parse.mockRestore();
  }
});

it("excludes a heredoc written to a shell file from pending programs", async () => {
  const analysis = await analyzeEmbedded(
    toolProgram("bash"),
    "cat > x.sh <<EOF\nprintf hello\nEOF",
  );
  expect(analysis?.sources).toMatchObject([
    {
      value: { text: "printf hello" },
      sinks: [{ kind: "file", path: "x.sh", mode: "overwrite" }],
      child: null,
    },
  ]);
  expect([...pendingProgramSources(analysis!)]).toEqual([]);
});

it("routes a Codex cell's Bash child output to unknown sinks", async () => {
  const command = "cat <<OUT\nstdout\nOUT\ncat 1>&2 <<ERR\nstderr\nERR";
  const cell = `tools.exec_command({cmd: ${JSON.stringify(command)}})`;

  await expect(
    analyzeEmbedded(toolProgram("codex-code-mode"), cell),
  ).resolves.toMatchObject({
    sources: [
      {
        value: { text: command },
        child: {
          language: "bash",
          text: command,
          sources: [
            { value: { text: "stdout" }, sinks: [unknownOutput.stdout] },
            { value: { text: "stderr" }, sinks: [unknownOutput.stderr] },
          ],
        },
      },
    ],
  });
});

it.each(["stdout", "stderr"] as const)(
  "joins conflicting %s independently for a shared code-mode Bash literal",
  async (conflict) => {
    const command = "cat <<OUT\nstdout\nOUT\ncat 1>&2 <<ERR\nstderr\nERR";
    const cell = [
      `const command = ${JSON.stringify(command)};`,
      "tools.exec_command({cmd: command});",
      "tools.exec_command({cmd: command});",
      `// ${conflict} differs between the two calls`,
    ].join("\n");
    const file = {
      kind: "file",
      path: "shared.md",
      mode: "overwrite",
    } as const;
    const output = { stdout: file, stderr: file };
    const analyzeCell = codeModeFlow.analyzeCodeModeCell;
    // Real code-mode calls currently all produce identical output bindings.
    const producer = vi.spyOn(codeModeFlow, "analyzeCodeModeCell");
    producer.mockImplementationOnce((root, text) => {
      const document = analyzeCell(root, text);
      return {
        ...document,
        sources: document.sources.map((source) => ({
          ...source,
          sinks: source.sinks.map((sink, index) =>
            sink.kind === "program"
              ? {
                  ...sink,
                  output: {
                    stdout: { ...file },
                    stderr: { ...file },
                    [conflict]:
                      index === 0 ? file : { ...file, path: "other.md" },
                  },
                }
              : sink,
          ),
        })),
      };
    });
    try {
      const joined = { ...output, [conflict]: unknownOutput[conflict] };
      await expect(
        analyzeEmbedded(toolProgram("codex-code-mode"), cell),
      ).resolves.toMatchObject({
        sources: [
          {
            value: { text: command },
            child: {
              language: "bash",
              sources: [
                { value: { text: "stdout" }, sinks: [joined.stdout] },
                { value: { text: "stderr" }, sinks: [joined.stderr] },
              ],
            },
          },
        ],
      });
    } finally {
      producer.mockRestore();
    }
  },
);

it("peeks at the Bash analysis after it has loaded", async () => {
  const source = "printf hello";

  expect(
    getCachedEmbeddedAnalysis(toolProgram("bash"), source),
  ).toBeUndefined();
  const analysis = await analyzeEmbedded(toolProgram("bash"), source);
  expect(analysis).toMatchObject({ language: "bash", text: source });
  expect(getCachedEmbeddedAnalysis(toolProgram("bash"), source)).toEqual(
    analysis,
  );
});

it("returns null for a Bash parse failure", async () => {
  const source = "if";

  await expect(
    analyzeEmbedded(toolProgram("bash"), source),
  ).resolves.toBeNull();
  expect(getCachedEmbeddedAnalysis(toolProgram("bash"), source)).toBeNull();
  await expect(loadShellFixture(source)).resolves.toMatchObject({
    ok: false,
    reason: "unsafe_shell_syntax",
  });
});

it("returns null when loading the Bash parse rejects", async () => {
  const source = "printf unavailable";
  const load = vi
    .spyOn(shellParser, "loadParsedShellDocument")
    .mockRejectedValueOnce(new Error("Bash parser unavailable"));
  try {
    await expect(
      analyzeEmbedded(toolProgram("bash"), source),
    ).resolves.toBeNull();
    expect(load).toHaveBeenCalledExactlyOnceWith(source);
  } finally {
    load.mockRestore();
  }
});

it("handles an unexpected real parse rejection once in streaming mode", async () => {
  const source = "echo unexpected-streaming-parse-error";
  const load = vi
    .spyOn(shellParser, "loadParsedShellDocument")
    .mockRejectedValueOnce(new Error("Unexpected Bash parser fault"));
  try {
    await expect(
      loadEmbedded(toolProgram("bash"), source, "streaming"),
    ).resolves.toBeNull();
    expect(load).toHaveBeenCalledExactlyOnceWith(source);
  } finally {
    load.mockRestore();
  }
});

it("keeps the final prefix when only the repair parse rejects", async () => {
  const source = "echo good; echo 'review";
  const candidate = source + "'";
  const original = shellParser.loadParsedShellDocument;
  const load = vi
    .spyOn(shellParser, "loadParsedShellDocument")
    .mockImplementation((text) =>
      text === candidate
        ? Promise.reject(new Error("Candidate parser fault"))
        : original(text),
    );
  try {
    const program = toolProgram("bash");
    const streaming = await loadEmbedded(program, source, "streaming");
    expect(streaming?.sources[0]?.value.text).toBe("good");
    expect(streaming).toBe(await loadEmbedded(program, source, "final"));
    expect(load.mock.calls).toEqual([[source], [candidate]]);
  } finally {
    load.mockRestore();
  }
});

it("keeps Bash analysis when a nested Bash payload cannot parse", async () => {
  const source = "bash -c 'cat <<EOF'";

  const analysis = await analyzeEmbedded(toolProgram("bash"), source);
  expect(analysis).toMatchObject({
    language: "bash",
    text: source,
    sources: [
      {
        layout: "inline",
        value: { text: "cat <<EOF" },
        sinks: [
          {
            kind: "program",
            language: "bash",
            channel: "argv",
            output: toolOutput,
          },
        ],
        child: null,
      },
    ],
  });
  expect(getCachedEmbeddedAnalysis(toolProgram("bash"), source)).toEqual(
    analysis,
  );
});

it("starts loading the Bash parse before returning", async () => {
  const source = "printf synchronous";
  const load = vi.spyOn(shellParser, "loadParsedShellDocument");
  try {
    const analysis = analyzeEmbedded(toolProgram("bash"), source);
    expect(load).toHaveBeenCalledExactlyOnceWith(source);
    await analysis;
  } finally {
    load.mockRestore();
  }
});

it("peeks a complete Bash parent after its child's parsed document is evicted", async () => {
  const child = "ruby -e 'puts 8675309'";
  const parent = `bash -c "${child}"`;
  const analysis = await analyzeEmbedded(toolProgram("bash"), parent);
  expect(analysis?.sources[0]?.child?.sources[0]?.value.text).toBe(
    "puts 8675309",
  );

  for (let index = 0; index < 8; index++) {
    await loadShellFixture(parent);
    await loadShellFixture(`echo ast_cache_probe_${index}`);
  }
  expect(shellParser.getCachedParsedShellDocument(parent)?.ok).toBe(true);
  expect(shellParser.getCachedParsedShellDocument(child)).toBeUndefined();
  expect(getCachedEmbeddedAnalysis(toolProgram("bash"), parent)).toEqual(
    analysis,
  );
});

it("evicts the least recently analyzed Bash flow after eight entries", async () => {
  const oldest = "echo flow-cache-oldest";
  const recent = "echo flow-cache-recent";
  const fillers = Array.from(
    { length: 6 },
    (_, index) => `echo flow-cache-fill-${index}`,
  );
  for (const source of [recent, oldest, ...fillers]) {
    await analyzeEmbedded(toolProgram("bash"), source);
  }
  await analyzeEmbedded(toolProgram("bash"), recent);
  const overflow = "echo flow-cache-overflow";
  await analyzeEmbedded(toolProgram("bash"), overflow);

  expect(
    getCachedEmbeddedAnalysis(toolProgram("bash"), oldest),
  ).toBeUndefined();
  for (const source of [recent, ...fillers, overflow]) {
    expect(getCachedEmbeddedAnalysis(toolProgram("bash"), source)?.text).toBe(
      source,
    );
  }
});

it("peeks a newly settled Bash parent after its nested payloads fill the cache", async () => {
  const bodies = Array.from({ length: 13 }, (_, index) => `puts ${index}`);
  const parent = bodies
    .map((body) => "bash -c " + JSON.stringify(`bash -c 'ruby -e "${body}"'`))
    .join("; ");
  const flow = await analyzeEmbedded(toolProgram("bash"), parent);
  expect(
    flow?.sources.map(
      (source) => source.child?.sources[0]?.child?.sources[0]?.value.text,
    ),
  ).toEqual(bodies);
  expect(getCachedEmbeddedAnalysis(toolProgram("bash"), parent)).toBe(flow);
});

it("keys Bash flow and deduplicates concurrent loads by inherited output", async () => {
  const source = "cat <<'EOF'\n# context cache test\nEOF";
  const top = toolProgram("bash");
  const redirected = {
    ...top,
    output: {
      ...top.output,
      stdout: { kind: "file", path: "cache.md", mode: "overwrite" },
    },
  } as const;
  const first = analyzeEmbedded(top, source);
  const second = analyzeEmbedded(redirected, source);
  expect(analyzeEmbedded(top, source)).toBe(first);
  expect(analyzeEmbedded(redirected, source)).toBe(second);
  const [original, redirectedFlow] = await Promise.all([first, second]);
  expect(original?.sources[0]?.sinks).toEqual([top.output.stdout]);
  expect(redirectedFlow?.sources[0]?.sinks).toEqual([redirected.output.stdout]);
  expect(getCachedEmbeddedAnalysis(top, source)).toBe(original);
  expect(getCachedEmbeddedAnalysis(redirected, source)).toBe(redirectedFlow);
});

it("reuses Python analysis across output contexts", async () => {
  const source = "# context cache test\npass";
  const top = toolProgram("python");
  const captured = { ...top, output: unknownOutput };
  const flow = await analyzeEmbedded(top, source);
  expect(flow).not.toBeNull();
  expect(await analyzeEmbedded(captured, source)).toBe(flow);
  expect(getCachedEmbeddedAnalysis(captured, source)).toBe(flow);
});

it.each(["cat -", "cat -n", "sort -u", "mysql -uroot"])(
  "rejects a published heredoc operator that absorbs a word after %s",
  async (command) => {
    const source = command + "<<E\nx\nE";
    const start = command.lastIndexOf(" ") + 1;
    await expect(loadShellFixture(source)).resolves.toEqual({
      ok: false,
      reason: "unsafe_shell_syntax",
      issue: "heredoc_operator",
      span: { start, end: command.length + 2 },
    });
    await expect(
      analyzeEmbedded(toolProgram("bash"), source),
    ).resolves.toBeNull();
  },
);

it.each([
  ["cat <<-F\ny\nF", "indented", { start: 17, end: 20 }],
  ["cat <<'x-y'\ny\nx-y", "unsupported_delimiter", { start: 19, end: 24 }],
  ["cat <<F\ny\nF ", "incomplete", { start: 17, end: 24 }],
  ["cat >a <<A\nx\\\nA\nA", "terminator_mismatch", { start: 27, end: 28 }],
] as const)(
  "preserves the normalization failure %s after a glued operator",
  async (tail, issue, span) => {
    const source = "cat -<<E\nx\nE\n" + tail;
    await expect(loadShellFixture(source)).resolves.toMatchObject({
      ok: false,
      reason: "invalid_heredoc",
      issue,
      span,
    });
  },
);

it.each([
  ["command substitution", "echo \"$(cat -<<'EOF'\nbody\nEOF\n)\""],
  ["subshell", "(cat -<<E\nbody\nE\n)"],
  ["if body", "if true; then cat -<<E\nbody\nE\nfi"],
  ["for body", "for i in 1; do cat -<<E\nbody\nE\ndone"],
  ["function body", "f() { cat -<<E\nbody\nE\n}"],
  [
    "commit message substitution",
    "git commit -m \"$(cat -<<'EOF'\nmsg\nEOF\n)\"",
  ],
])("keeps rich siblings of an unpublished heredoc in a %s", async (_, tail) => {
  const source = "cat > a.md <<'A'\n# a\nA\n" + tail;
  const parsed = await loadShellFixture(source);
  expect(parsed.ok).toBe(true);
  if (!parsed.ok) throw new Error("expected a Bash document");
  expect(parsed.document.redirects.map(({ kind }) => kind)).toEqual([
    "file",
    "heredoc",
  ]);
  const flow = await analyzeEmbedded(toolProgram("bash"), source);
  expect(flow?.text).toBe(source);
  expect(
    buildFlowSourceTree(flow!).segments.flatMap((segment) =>
      segment.kind === "embed" && segment.presentation?.kind === "rich"
        ? [segment.content.language]
        : [],
    ),
  ).toEqual(["markdown"]);
});

const completeHeredoc = "cat > a.md <<'A'\n# a\nA\n";
const incompleteHeredoc = "cat > b.md <<'B'\n# par";

it.each([
  ["unfinished second heredoc", completeHeredoc, incompleteHeredoc],
  ["unfinished header", completeHeredoc, "cat > b.md <<'B"],
  ["missing list operand", completeHeredoc, "a &&"],
  ["trailing backslash", completeHeredoc, "a " + "\\"],
  ["escaped newline before a quote", completeHeredoc, "a " + "\\" + "\n'"],
  ["unterminated quote", completeHeredoc, "echo '"],
  [
    "CRLF",
    completeHeredoc.replaceAll("\n", "\r\n"),
    incompleteHeredoc.replaceAll("\n", "\r\n"),
  ],
  ["semicolon", completeHeredoc + "true;", " echo '"],
])("renders a lossless Bash prefix before %s", async (_, prefix, suffix) => {
  const source = prefix + suffix;
  await expect(loadShellFixture(source)).resolves.toMatchObject({
    ok: false,
    completePrefix: { source: prefix },
  });

  const program = toolProgram("bash");
  expect(getCachedEmbeddedAnalysis(program, source)).toBeUndefined();
  const flow = await analyzeEmbedded(program, source);
  expect(flow).toMatchObject({ language: "bash", text: source });
  expect(getCachedEmbeddedAnalysis(program, source)).toEqual(flow);
  const pieces = buildSourceRenderPieces(buildFlowSourceTree(flow!));
  expect(pieces.filter((piece) => piece.kind === "rich")).toEqual([
    expect.objectContaining({ mode: "rich-markdown", text: "# a" }),
  ]);
  expect(pieces.at(-1)).toMatchObject({
    kind: "inline",
    language: "bash",
    projectedInline: false,
  });
  expect(pieces.at(-1)?.text.endsWith(suffix)).toBe(true);
  expect(
    pieces
      .map((piece) => (piece.kind === "rich" ? piece.sourceText : piece.text))
      .join(""),
  ).toBe(source);
});

it("renders Markdown before an unterminated redirect target", async () => {
  const source = completeHeredoc + 'cat <&"';
  const flow = await analyzeEmbedded(toolProgram("bash"), source);
  expect(flow).not.toBeNull();
  expect(buildSourceRenderPieces(buildFlowSourceTree(flow!))).toContainEqual(
    expect.objectContaining({
      kind: "rich",
      mode: "rich-markdown",
      text: "# a",
    }),
  );
});

it.each([
  ["bash -c 'true'", true],
  ["bash -c 'true'\necho \"x\"", false],
  ["bash -c 'true'\necho \"", false],
])(
  "computes ownership against the full Bash input %j",
  async (text, ownsWholeCommand) => {
    const program = toolProgram("bash");
    const flow = await analyzeEmbedded(program, text);
    expect(flow?.text).toBe(text);
    expect(flow?.sources[0]?.origin.attributes?.ownsWholeCommand).toBe(
      ownsWholeCommand,
    );
    expect(getCachedEmbeddedAnalysis(program, text)).toBe(flow);
  },
);

it("keeps whole-command ownership local to a completely parsed child", async () => {
  const text = 'bash -c \'bash -c "true"\'\necho "';
  const flow = await analyzeEmbedded(toolProgram("bash"), text);
  const wrapper = flow?.sources[0];
  expect(wrapper?.origin.attributes?.ownsWholeCommand).toBe(false);
  expect(wrapper?.child?.sources[0]?.origin.attributes?.ownsWholeCommand).toBe(
    true,
  );
});

it("keeps the program stdin block in a recovered Bash prefix", async () => {
  const text = 'python3 <<E\nprint(1)\nE\necho "';
  const flow = await analyzeEmbedded(toolProgram("bash"), text);
  expect(flow?.text).toBe(text);
  expect(hasProgramStdinBlock(flow!)).toBe(true);
});

it("does not treat a continued child edge as a prefix boundary", async () => {
  const source = "a " + "\\" + "\n'";
  await expect(loadShellFixture(source)).resolves.toMatchObject({
    completePrefix: null,
  });
  await expect(
    analyzeEmbedded(toolProgram("bash"), source),
  ).resolves.toBeNull();
});

it("does not recover a heredoc whose pipeline is unfinished", async () => {
  const source = completeHeredoc.trimEnd() + " |";
  await expect(loadShellFixture(source)).resolves.toMatchObject({
    ok: false,
    completePrefix: null,
  });
  const program = toolProgram("bash");
  await expect(analyzeEmbedded(program, source)).resolves.toBeNull();
  expect(getCachedEmbeddedAnalysis(program, source)).toBeNull();
});

it.each([
  "cat -<<E\nx\nE\necho '",
  'cat -n<<E\nb\nE\necho "',
  completeHeredoc + 'cat -n<<E\nb\nE\necho "',
])(
  "does not recover a prefix containing an invalid native heredoc operator: %j",
  async (source) => {
    await expect(loadShellFixture(source)).resolves.toMatchObject({
      ok: false,
      completePrefix: null,
    });
    await expect(
      analyzeEmbedded(toolProgram("bash"), source),
    ).resolves.toBeNull();
  },
);

it("retains a rich sibling of a wrapper whose Bash prefix is rejected", async () => {
  const payload = "sort -u<<E\nb\nE\na &&";
  const source = completeHeredoc + "bash -c '" + payload + "'";
  const flow = await analyzeEmbedded(toolProgram("bash"), source);
  expect(
    flow?.sources.find(({ value }) => value.text === payload)?.child,
  ).toBeNull();
  expect(
    buildSourceRenderPieces(buildFlowSourceTree(flow!)).filter(
      (piece) => piece.kind === "rich",
    ),
  ).toEqual([expect.objectContaining({ mode: "rich-markdown", text: "# a" })]);
});

it("retains other Code Mode commands when a Bash prefix is rejected", async () => {
  const commands = [
    completeHeredoc + "ls",
    completeHeredoc + 'cat -n<<E\nb\nE\necho "',
  ];
  const source = commands
    .map((cmd) => `await tools.exec_command({cmd: ${JSON.stringify(cmd)}});`)
    .join("\n");
  const flow = await analyzeEmbedded(toolProgram("codex-code-mode"), source);
  expect(flow?.sources.map(({ value }) => value.text)).toEqual(commands);
  expect(flow?.sources[1]?.child).toBeNull();
  const sibling = flow?.sources[0]?.child;
  expect(sibling?.text).toBe(commands[0]);
  expect(buildSourceRenderPieces(buildFlowSourceTree(sibling!))).toContainEqual(
    expect.objectContaining({
      kind: "rich",
      mode: "rich-markdown",
      text: "# a",
    }),
  );
});

it.each(["cat >&-", "cat <&foo"])(
  "recovers before a redirect rejection with a native error: %s",
  async (redirect) => {
    const prefix = "cat > a.md <<E\nx\nE\n";
    const legacyOnly = prefix + redirect;
    const source = legacyOnly + "\necho '";
    const diagnostic = await loadShellFixture(legacyOnly);
    expect(diagnostic).toMatchObject({
      issue: "error_node",
      completePrefix: null,
    });
    await expect(loadShellFixture(source)).resolves.toMatchObject({
      ...diagnostic,
      completePrefix: { source: prefix },
    });
    const flow = await analyzeEmbedded(toolProgram("bash"), source);
    expect(flow?.text).toBe(source);
    expect(flow?.sources[0]?.sinks).toContainEqual({
      kind: "file",
      path: "a.md",
      mode: "overwrite",
    });
  },
);

it("rejects a candidate containing a word-boundary violation masked by redirect validation", async () => {
  const prefix = "cat > a.md <<E\nx\nE\ncat >\nf\n";
  await expect(loadShellFixture(prefix)).resolves.toMatchObject({
    issue: "word_boundary",
  });
  const source = prefix + "cat >&-\necho '";
  const parse = vi.spyOn(Parser.prototype, "parse");
  try {
    await expect(loadShellFixture(source)).resolves.toMatchObject({
      issue: "error_node",
      completePrefix: null,
    });
    // Verification rejects the forced re-parse of both the source and the prefix.
    expect(parse.mock.calls.map(([text]) => text)).toEqual([
      source,
      "cat > a.md <<E\nx\nE\ncat >;f\ncat >&-\necho '",
      prefix,
      "cat > a.md <<E\nx\nE\ncat >;f\n",
    ]);
    await expect(
      analyzeEmbedded(toolProgram("bash"), source),
    ).resolves.toBeNull();
  } finally {
    parse.mockRestore();
  }
});

const streamingShellCases = [
  ["open quote", "echo 'a"],
  ["trailing pipe", "git log --oneline -n 5 |"],
  ["open Python argument", "python -c 'print("],
  ["open TypeScript heredoc", "cat > f.ts <<'EOF'\nconst x = 1;"],
] as const;

it.each(streamingShellCases)(
  "builds a streaming Bash tree for an %s and leaves the final input raw",
  async (_label, command) => {
    const program = toolProgram("bash");
    const flow = await analyzeEmbedded(program, command, "streaming");
    assert(flow);
    expect(flow.text).toBe(command);
    await expect(
      analyzeEmbedded(program, command, "final"),
    ).resolves.toBeNull();
  },
);

it("previews an incomplete Python argument", async () => {
  const flow = await analyzeEmbedded(
    toolProgram("bash"),
    streamingShellCases[2][1],
    "streaming",
  );
  assert(flow);
  const embed = buildFlowSourceTree(flow).segments.find(
    ({ kind }) => kind === "embed",
  );
  expect(embed).toMatchObject({
    content: { language: "python", text: "print(" },
  });
});

it("previews an open TypeScript heredoc without a synthetic newline", async () => {
  const flow = await analyzeEmbedded(
    toolProgram("bash"),
    streamingShellCases[3][1],
    "streaming",
  );
  assert(flow);
  expect(flow.sources).toMatchObject([
    { layout: "block", value: { text: "const x = 1;" } },
  ]);
  const embed = buildFlowSourceTree(flow).segments.find(
    ({ kind }) => kind === "embed",
  );
  expect(embed).toMatchObject({
    content: { language: "typescript", text: "const x = 1;" },
  });
});

it("renders an inner Markdown heredoc while its Bash argument is open", async () => {
  const script = "cat > a.md <<EOF\n# hi";
  const command = `bash -c '${script}`;
  captureShellFixture(command + "\nEOF\n'");
  const flow = await loadEmbedded(toolProgram("bash"), command, "streaming");
  const child = flow?.sources[0]?.child;
  assert(child);
  expect(child).toMatchObject({
    language: "bash",
    text: script,
    sources: [
      {
        layout: "block",
        origin: { construct: "heredoc-body" },
        value: { text: "# hi" },
        sinks: [{ kind: "file", path: "a.md", mode: "overwrite" }],
      },
    ],
  });
  expect(buildSourceRenderPieces(buildFlowSourceTree(child))).toContainEqual(
    expect.objectContaining({
      kind: "rich",
      mode: "rich-markdown",
      text: "# hi",
    }),
  );
});

it("shows a file fragment before the Python heredoc terminator arrives", async () => {
  const program = toolProgram("bash");
  const body = "python - <<PY\nopen('x.md','w').write('# x')";
  for (const suffix of ["", "\n", "\nP", "\nPY", "\nPY\necho 'tail"]) {
    const flow = await analyzeEmbedded(program, body + suffix, "streaming");
    expect(
      flow?.sources.find(({ origin }) => origin.construct === "heredoc-body"),
    ).toMatchObject({
      child: { language: "python", sources: [{ value: { text: "# x" } }] },
    });
  }
});

it("renders the Markdown write in an open Python heredoc", async () => {
  const command = pythonHeredoc.slice(0, -"\nEOF".length);
  const flow = await analyzeEmbedded(toolProgram("bash"), command, "streaming");
  const child = flow?.sources[0]?.child;
  assert(child);
  expect(child).toMatchObject(pythonSource.child);
  const embed = buildFlowSourceTree(child).segments.find(
    (segment) => segment.kind === "embed" && segment.content.text === markdown,
  );
  expect(embed).toMatchObject({ content: { language: "markdown" } });
});

it("keeps Python source spans in bounds mid-statement in an open heredoc", async () => {
  const command = pythonHeredoc.slice(0, -"s)\nEOF".length);
  const flow = await analyzeEmbedded(toolProgram("bash"), command, "streaming");
  assert(flow?.sources[0]?.child);
  expectSourceBounds(flow, command);
});

const pythonArgument = 'open("stream.md", "w").write("# Streamed")';

it("attaches Python children while their argument streams", async () => {
  const flow = await analyzeEmbedded(
    toolProgram("bash"),
    `python -c '${pythonArgument}`,
    "streaming",
  );
  expect(flow?.sources).toMatchObject([
    {
      value: { text: pythonArgument },
      child: {
        language: "python",
        sources: [
          {
            value: { text: "# Streamed" },
            sinks: [{ kind: "file-fragment", path: "stream.md" }],
          },
        ],
      },
    },
  ]);
});

it("attaches Python inside an open heredoc inside an open Bash argument", async () => {
  const flow = await analyzeEmbedded(
    toolProgram("bash"),
    `bash -c 'python3 - <<EOF\n${nestedPythonScript}`,
    "streaming",
  );
  expect(flow?.sources[0]?.child).toMatchObject({
    language: "bash",
    sources: [
      {
        origin: { construct: "heredoc-body" },
        child: {
          language: "python",
          text: nestedPythonScript,
          sources: [
            {
              value: { text: "# hi" },
              sinks: [{ kind: "file-fragment", path: "a.md" }],
            },
          ],
        },
      },
    ],
  });
});

it("attaches Python children once their payload closes during streaming", async () => {
  const open = `python -c '${pythonArgument}`;
  const program = toolProgram("bash");
  for (const suffix of ["'", "'; echo 'tail"]) {
    const closed = await analyzeEmbedded(program, open + suffix, "streaming");
    expect(closed?.sources[0]?.child, JSON.stringify(suffix)).toMatchObject({
      language: "python",
      sources: [{ value: { text: "# Streamed" } }],
    });
  }
});

const unfinishedBash = 'echo "a';

it("repairs an open Bash argument without caching the result as final", async () => {
  const flow = await analyzeEmbedded(
    toolProgram("bash"),
    `bash -c '${unfinishedBash}`,
    "streaming",
  );
  const source = flow?.sources[0];
  assert(source?.child);
  expect(source.child).toMatchObject({
    language: "bash",
    text: unfinishedBash,
    sources: [
      { origin: { construct: "echo-arguments" }, value: { text: "a" } },
    ],
  });
  const program = childProgram(source);
  expect(getCachedEmbeddedAnalysis(program, unfinishedBash, "final")).not.toBe(
    source.child,
  );
  await expect(
    loadEmbedded(program, unfinishedBash, "final"),
  ).resolves.toBeNull();
});

it("leaves a closed Bash argument with invalid syntax in final mode", async () => {
  const command = `bash -c '${unfinishedBash}'; echo 'tail`;
  const repair = vi.spyOn(shellTailRepair, "shellTailRepair");
  try {
    const flow = await analyzeEmbedded(
      toolProgram("bash"),
      command,
      "streaming",
    );
    expect(flow?.sources[0]).toMatchObject({
      value: { text: unfinishedBash },
      child: null,
    });
    expect(repair).toHaveBeenCalledWith(command);
    expect(repair).not.toHaveBeenCalledWith(unfinishedBash);
  } finally {
    repair.mockRestore();
  }
});

it.each([
  ["Markdown splice", pythonScript],
  ["nested Markdown write", nestedPythonScript],
])("analyses every Python prefix of a %s", async (_label, script) => {
  for (let end = 0; end <= script.length; end++) {
    const prefix = script.slice(0, end);
    const flow = await analyzeEmbedded(toolProgram("python"), prefix, "final");
    expect(flow?.text, JSON.stringify(prefix)).toBe(prefix);
    expectSourceBounds(flow!, prefix);
  }
});

it.each([
  ["echo", `echo "open('x.md','w').write('# x')"`],
  ["printf format", `printf "open('x.md','w').write('# x')"`],
  ["printf argument", `printf %s "open('x.md','w').write('# x')"`],
])(
  "attaches Python children for a closed %s operand before a streaming tail",
  async (_label, command) => {
    const flow = await analyzeEmbedded(
      toolProgram("bash"),
      command + " | python; echo 'tail",
      "streaming",
    );
    expect(flow?.sources[0]?.child).toMatchObject({
      language: "python",
      sources: [{ value: { text: "# x" } }],
    });
  },
);

it.each([
  ["cat -n<<E\nx\nE", "heredoc_operator"],
  ["cat <<A <<B\nfirst\nA\nsecond\nB\n", "same_line"],
])("uses the final result for %s (%s)", async (command, issue) => {
  await expect(loadShellFixture(command)).resolves.toMatchObject({
    ok: false,
    issue,
  });
  const program = toolProgram("bash");
  const final = await analyzeEmbedded(program, command, "final");
  const repair = vi.spyOn(shellTailRepair, "shellTailRepair");
  try {
    expect(await analyzeEmbedded(program, command, "streaming")).toBe(final);
    expect(repair).not.toHaveBeenCalled();
  } finally {
    repair.mockRestore();
  }
});

it.each([
  ["echo $((1 + 2)) tail", "echo $((1 + 2"],
  ["echo $((1 + (2))) tail", "echo $((1 + (2"],
  ["echo $(cat <<EOF\nbody\nEOF\n) tail", "echo $(cat "],
  ["echo x | \\\ncat", "echo x"],
  ["echo x 2> \\\nfile", "echo x"],
])("keeps a tree across adjacent frames of %j", async (command, start) => {
  const program = toolProgram("bash");
  for (let end = start.length; end <= command.length; end++) {
    const prefix = command.slice(0, end);
    const flow = await analyzeEmbedded(program, prefix, "streaming");
    expect(flow?.text, JSON.stringify(prefix)).toBe(prefix);
  }
});

it("falls back while an arithmetic operator is missing its operand", async () => {
  await expect(
    analyzeEmbedded(toolProgram("bash"), "echo $((1 +", "streaming"),
  ).resolves.toBeNull();
});
