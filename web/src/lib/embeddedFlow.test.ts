import { beforeAll, expect, it, vi } from "vitest";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import {
  analyzeEmbedded,
  getCachedEmbeddedAnalysis,
  pendingProgramSources,
} from "./embeddedFlow";
import { buildFlowSourceTree } from "./contentFlow";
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
    await expect(analyzeEmbedded("bash", command)).resolves.toMatchObject({
      sources: [source],
    });
  },
);

it("attaches Python analysis inside a Codex cell's Bash child", async () => {
  const cell = `tools.exec_command({cmd: ${JSON.stringify(pythonHeredoc)}})`;
  await expect(analyzeEmbedded("codex-code-mode", cell)).resolves.toMatchObject(
    {
      sources: [bashSource(pythonHeredoc)],
    },
  );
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

  const analysis = await analyzeEmbedded("bash", pythonHeredoc);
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
    "bash",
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
    expect(getCachedEmbeddedAnalysis("python", script)).toBeUndefined();
    expect(getCachedEmbeddedAnalysis("bash", command)).toBeUndefined();

    const analysis = await analyzeEmbedded("bash", command);
    const python = getCachedEmbeddedAnalysis("python", script);
    expect(python).toMatchObject({
      language: "python",
      text: script,
      sources: [{ value: { text: "# Cached" } }],
    });
    expect(analysis?.sources[0]?.child).toBe(python);
    expect(getCachedEmbeddedAnalysis("bash", command)?.sources[0]?.child).toBe(
      python,
    );
    expect(
      parse.mock.calls.filter(([grammar]) => grammar === "python"),
    ).toEqual([["python", script, expect.any(Function)]]);
  } finally {
    parse.mockRestore();
  }
});

it("excludes a heredoc written to a shell file from pending programs", async () => {
  const analysis = await analyzeEmbedded(
    "bash",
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

it("attaches Bash analysis to a Codex cell's exec command", async () => {
  const command = "printf from-codex";
  const cell = `tools.exec_command({cmd: ${JSON.stringify(command)}})`;

  await expect(analyzeEmbedded("codex-code-mode", cell)).resolves.toMatchObject(
    {
      sources: [
        {
          value: { text: command },
          child: { language: "bash", text: command },
        },
      ],
    },
  );
});

it("peeks at the Bash analysis after it has loaded", async () => {
  const source = "printf hello";

  expect(getCachedEmbeddedAnalysis("bash", source)).toBeUndefined();
  const analysis = await analyzeEmbedded("bash", source);
  expect(analysis).toMatchObject({ language: "bash", text: source });
  expect(getCachedEmbeddedAnalysis("bash", source)).toEqual(analysis);
});

it("returns null for a Bash parse failure", async () => {
  const source = "if";

  await expect(analyzeEmbedded("bash", source)).resolves.toBeNull();
  expect(getCachedEmbeddedAnalysis("bash", source)).toBeNull();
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
    await expect(analyzeEmbedded("bash", source)).resolves.toBeNull();
    expect(load).toHaveBeenCalledExactlyOnceWith(source);
  } finally {
    load.mockRestore();
  }
});

it("keeps Bash analysis when a nested Bash payload cannot parse", async () => {
  const source = "bash -c 'cat <<EOF'";

  const analysis = await analyzeEmbedded("bash", source);
  expect(analysis).toMatchObject({
    language: "bash",
    text: source,
    sources: [
      {
        layout: "inline",
        value: { text: "cat <<EOF" },
        sinks: [{ kind: "program", language: "bash", channel: "argv" }],
        child: null,
      },
    ],
  });
  expect(getCachedEmbeddedAnalysis("bash", source)).toEqual(analysis);
});

it("starts loading the Bash parse before returning", async () => {
  const source = "printf synchronous";
  const load = vi.spyOn(shellParser, "loadParsedShellDocument");
  try {
    const analysis = analyzeEmbedded("bash", source);
    expect(load).toHaveBeenCalledExactlyOnceWith(source);
    await analysis;
  } finally {
    load.mockRestore();
  }
});

it("peeks a complete Bash parent after its child's parsed document is evicted", async () => {
  const child = "ruby -e 'puts 8675309'";
  const parent = `bash -c "${child}"`;
  const analysis = await analyzeEmbedded("bash", parent);
  expect(analysis?.sources[0]?.child?.sources[0]?.value.text).toBe(
    "puts 8675309",
  );

  for (let index = 0; index < 8; index++) {
    await shellParser.loadParsedShellDocument(parent);
    await shellParser.loadParsedShellDocument(`echo ast_cache_probe_${index}`);
  }
  expect(shellParser.getCachedParsedShellDocument(parent)?.ok).toBe(true);
  expect(shellParser.getCachedParsedShellDocument(child)).toBeUndefined();
  expect(getCachedEmbeddedAnalysis("bash", parent)).toEqual(analysis);
});

it("evicts the least recently analyzed Bash flow after eight entries", async () => {
  const oldest = "echo flow-cache-oldest";
  const recent = "echo flow-cache-recent";
  const fillers = Array.from(
    { length: 6 },
    (_, index) => `echo flow-cache-fill-${index}`,
  );
  for (const source of [recent, oldest, ...fillers]) {
    await analyzeEmbedded("bash", source);
  }
  await analyzeEmbedded("bash", recent);
  const overflow = "echo flow-cache-overflow";
  await analyzeEmbedded("bash", overflow);

  expect(getCachedEmbeddedAnalysis("bash", oldest)).toBeUndefined();
  for (const source of [recent, ...fillers, overflow]) {
    expect(getCachedEmbeddedAnalysis("bash", source)?.text).toBe(source);
  }
});

it("peeks a newly settled Bash parent after its nested payloads fill the cache", async () => {
  const bodies = Array.from({ length: 13 }, (_, index) => `puts ${index}`);
  const parent = bodies
    .map((body) => "bash -c " + JSON.stringify(`bash -c 'ruby -e "${body}"'`))
    .join("; ");
  const flow = await analyzeEmbedded("bash", parent);
  expect(
    flow?.sources.map(
      (source) => source.child?.sources[0]?.child?.sources[0]?.value.text,
    ),
  ).toEqual(bodies);
  expect(getCachedEmbeddedAnalysis("bash", parent)).toBe(flow);
});
