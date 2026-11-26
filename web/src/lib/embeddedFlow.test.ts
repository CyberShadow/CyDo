import { beforeAll, expect, it, vi } from "vitest";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import {
  analyzeEmbedded,
  getCachedEmbeddedAnalysis,
  pendingProgramSources,
} from "./embeddedFlow";
import * as shellParser from "./shellParser";
import { configureTreeSitterAssets } from "./treeSitterRuntime";

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

const pythonScript = `note = """
# Release notes

The build is ready.
"""
open("notes.md", "w").write(note)`;
const pythonHeredoc = `python3 - <<'EOF'\n${pythonScript}\nEOF`;

it.each([
  ["Claude Bash heredoc", pythonHeredoc],
  ["Python -c argument", `python3 -c '${pythonScript}'`],
  [
    "heredoc inside a zsh wrapper",
    `/run/current-system/sw/bin/zsh -lc "${pythonHeredoc.replaceAll('"', '\\"')}"`,
  ],
])("finds the pending Python program in a %s", async (_route, command) => {
  const analysis = await analyzeEmbedded("bash", command);
  expect(analysis).not.toBeNull();
  expect([...pendingProgramSources(analysis!)]).toMatchObject([
    {
      language: "python",
      source: { value: { text: pythonScript }, child: null },
    },
  ]);
});

it("finds the pending Python program inside a Codex cell's Bash child", async () => {
  const cell = `tools.exec_command({cmd: ${JSON.stringify(pythonHeredoc)}})`;
  const analysis = await analyzeEmbedded("codex-code-mode", cell);
  expect(analysis).not.toBeNull();
  expect([...pendingProgramSources(analysis!)]).toMatchObject([
    {
      language: "python",
      source: { value: { text: pythonScript }, child: null },
    },
  ]);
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

it("returns null when Bash parses with a rejected diagnostic", async () => {
  const source = "bash -c 'cat <<EOF'";

  await expect(analyzeEmbedded("bash", source)).resolves.toBeNull();
  expect(getCachedEmbeddedAnalysis("bash", source)).toBeNull();
  await expect(
    shellParser.loadParsedShellDocument(source),
  ).resolves.toMatchObject({
    ok: true,
    document: {
      diagnostics: [{ kind: "child_parse_failed", reason: "invalid_heredoc" }],
    },
  });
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
