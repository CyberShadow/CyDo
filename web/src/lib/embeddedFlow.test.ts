import { toolOutput, unknownOutput } from "./contentFlow";
import { beforeAll, expect, it, vi } from "vitest";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import {
  toolProgram,
  analyzeEmbedded,
  getCachedEmbeddedAnalysis,
  pendingProgramSources,
} from "./embeddedFlow";
import { buildFlowSourceTree } from "./contentFlow";
import * as codeModeFlow from "./codeModeFlow";
import * as shellParser from "./shellParser";
import { configureTreeSitterAssets } from "./treeSitterRuntime";
import * as treeSitterTree from "./treeSitterTree";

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
    await shellParser.loadParsedShellDocument(command);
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
  await expect(
    shellParser.loadParsedShellDocument(source),
  ).resolves.toMatchObject({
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
    await shellParser.loadParsedShellDocument(parent);
    await shellParser.loadParsedShellDocument(`echo ast_cache_probe_${index}`);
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
    await expect(shellParser.loadParsedShellDocument(source)).resolves.toEqual({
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
    await expect(
      shellParser.loadParsedShellDocument(source),
    ).resolves.toMatchObject({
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
  const parsed = await shellParser.loadParsedShellDocument(source);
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
