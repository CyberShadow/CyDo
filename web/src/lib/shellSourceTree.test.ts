import {
  buildFlowSourceTree,
  resolveFlowLanguage,
  toolOutput,
} from "./contentFlow";
import { toolProgram, analyzeEmbedded } from "./embeddedFlow";
import { buildSourceRenderPieces } from "./sourceTreeRenderPlan";
import { assert, beforeAll, describe, expect, it, vi } from "vitest";
import {
  prepareEmbedProjection,
  type SourceNode,
  type SourceSegment,
} from "./sourceTree";
import {
  loadParsedShellDocument,
  type ParsedShellDocument,
} from "./shellParser";
import { configureTreeSitterAssets } from "./treeSitterRuntime";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import * as shellParser from "./shellParser";
import { shellInvocations } from "./shellCommandModel";
import { parseShellSemantic } from "./shellSemantic";
import {
  analyzeShellDocument,
  shellFlowDocument,
  hasProgramStdinBlock,
  isShellCommandWrapperEmbed,
} from "./shellSourceTree";

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

describe("hasProgramStdinBlock", () => {
  it.each([
    ["python3 - <<PY\nprint(1)\nPY", true],
    ["env FOO=1 python3 - <<EOF\nprint(1)\nEOF", true],
    ["cd /tmp && python3 - <<'EOF'\nprint(1)\nEOF\ngit diff | cat", true],
    [
      "/run/current-system/sw/bin/zsh -lc \"python - <<'PY'\nprint('x')\nPY\"",
      true,
    ],
    ["sqlite3 db <<'EOF'\nSELECT 1;\nEOF", true],
    ["bash <<SH\necho hi\nSH", true],
    ["cat > f.py <<EOF\nprint(1)\nEOF", false],
    ["python3 -c 'print(1)'", false],
    ["python3 foo.py <<EOF\nprint(1)\nEOF", false],
    [`zsh -lc "bash -lc 'cat README.md'"`, false],
  ] as const)(
    "reports a program stdin block for %j as %s",
    async (source, expected) => {
      const flow = await analyzeEmbedded(toolProgram("bash"), source);
      if (!flow) throw new Error("expected a Bash flow");
      expect(hasProgramStdinBlock(flow)).toBe(expected);
    },
  );
});

function findFirstEmbed(
  segments: SourceSegment[],
): Extract<SourceSegment, { kind: "embed" }> | null {
  return (
    segments.find(
      (segment): segment is Extract<SourceSegment, { kind: "embed" }> =>
        segment.kind === "embed",
    ) ?? null
  );
}

function buildValidatedTree(document: ParsedShellDocument) {
  return buildFlowSourceTree(shellFlowDocument(document, toolOutput));
}

async function buildLoadedShellSourceTree(source: string) {
  const flow = await analyzeEmbedded(toolProgram("bash"), source);
  assert(flow, source);
  return buildFlowSourceTree(flow);
}

function reconstructSource(node: {
  text: string;
  segments: SourceSegment[];
}): string {
  return node.segments
    .map((segment) => node.text.slice(segment.span.start, segment.span.end))
    .join("");
}

function expectPlainShell(tree: SourceNode, source: string) {
  expect(tree.language).toBe("bash");
  expect(findFirstEmbed(tree.segments)).toBeNull();
  expect(reconstructSource(tree)).toBe(source);
}

function expectBashLeaf(tree: SourceNode, payload: string) {
  const embed = findFirstEmbed(tree.segments);
  assert(embed);
  expect(embed.presentation).toBeUndefined();
  expect(embed.content).toMatchObject({
    language: "bash",
    text: payload,
    segments: [{ kind: "text", span: { start: 0, end: payload.length } }],
  });
}

describe("local shell source failures", () => {
  const sibling = "cat > g.md <<'MD'\n# Sibling\nMD";
  it.each([
    [
      "unsupported construct",
      "if true; then cat > f.md <<'EOF'\n# Hidden\nEOF\nfi; ",
      null,
    ],
    ["unsupported ||", "false || python3 - <<'EOF'\nprint(1)\nEOF\n", "text"],
    ["unsupported &", "python3 -c 'print(1)' & ", null],
    [
      "unsupported stdin arguments",
      "python3 foo.py <<'EOF'\nprint(1)\nEOF\n",
      "text",
    ],
    ["dynamic wrapper payload", 'bash -c "$X"; ', null],
    ["unsupported env option", "env -i python3 -c 'print(1)'; ", null],
    ["failed Bash child", `bash -c 'echo "unterminated'; `, "bash"],
  ] as const)(
    "isolates %s and keeps the Markdown sibling",
    async (_label, affected, language) => {
      const source = affected + sibling;
      const flow = await analyzeEmbedded(toolProgram("bash"), source);
      expect(flow, source).not.toBeNull();
      if (!flow) throw new Error("expected a Bash flow");
      const tree = buildFlowSourceTree(flow);

      const embeds = tree.segments.filter(
        (segment) => segment.kind === "embed",
      );
      const siblingStart = source.indexOf("# Sibling");
      const affectedText =
        language === "bash" ? 'echo "unterminated' : "print(1)";
      const affectedStart = source.indexOf(affectedText);
      expect(
        embeds.map(({ content, presentation, span }) => ({
          language: content.language,
          text: content.text,
          presentation,
          span,
        })),
      ).toEqual([
        ...(language === null
          ? []
          : [
              {
                language,
                text: affectedText,
                presentation: undefined,
                span: {
                  start: affectedStart,
                  end: affectedStart + affectedText.length,
                },
              },
            ]),
        {
          language: "markdown",
          text: "# Sibling",
          presentation: { kind: "rich" },
          span: { start: siblingStart, end: siblingStart + "# Sibling".length },
        },
      ]);
      expect(reconstructSource(tree)).toBe(source);
      if (language === "bash") expectBashLeaf(tree, 'echo "unterminated');

      const pieces = buildSourceRenderPieces(tree);
      const actual = pieces
        .filter((piece) => piece.sourceSpan.start < affected.length)
        .map((piece) => {
          if (piece.kind !== "inline")
            throw new Error("expected inline source");
          return {
            text: piece.text.slice(0, affected.length - piece.sourceSpan.start),
            language: piece.language,
            highlightSource: piece.highlightSource,
          };
        });
      if (language === null) {
        expect(actual).toEqual([
          { text: affected, language: "bash", highlightSource: tree },
        ]);
      } else {
        const affectedEmbed = embeds[0];
        assert(affectedEmbed);
        const payload = language === "text" ? "print(1)" : 'echo "unterminated';
        const start = affected.indexOf(payload);
        expect(actual).toEqual([
          {
            text: affected.slice(0, start),
            language: "bash",
            highlightSource: tree,
          },
          { text: payload, language, highlightSource: affectedEmbed.content },
          {
            text: affected.slice(start + payload.length),
            language: "bash",
            highlightSource: tree,
          },
        ]);
        expect(actual.map((piece) => piece.highlightSource === tree)).toEqual([
          true,
          false,
          true,
        ]);
        expect(actual[1]!.highlightSource).toBe(affectedEmbed.content);
      }
      expect(pieces.filter((piece) => piece.kind === "rich")).toMatchObject([
        { mode: "rich-markdown", language: "markdown", text: "# Sibling" },
      ]);
      expect(
        pieces
          .map((piece) =>
            piece.kind === "rich" ? piece.sourceText : piece.text,
          )
          .join(""),
      ).toBe(source);
    },
  );
});

it.each([
  ["|| true", "text"],
  ["|& cat", "text"],
  ["| cat |& true", "text"],
  ["&& true || false", "text"],
  ["| cat && true || false", "text"],
  ["&& cat |& true", "python"],
  ["| cat", "python"],
])("renders an interpreter heredoc with %s as %s", async (header, language) => {
  const source = `python3 - <<PY ${header}\nprint(7)\nPY`;
  const flow = await analyzeEmbedded(toolProgram("bash"), source);
  assert(flow);
  const tree = buildFlowSourceTree(flow);
  expect(findFirstEmbed(tree.segments)).toMatchObject({
    content: { language, text: "print(7)" },
  });
  expect(reconstructSource(tree)).toBe(source);
});

it.each([
  [" && ", " || true", false],
  [" | ", " |& cat", false],
  [" | ", " |& true && true", false],
  [" | ", " | true || true && true", false],
  [" | ", " || true", false],
  [" && cat | ", " |& cat", true],
  [" | cat && ", " |& cat", true],
  [" && ", " | cat && true || false", false],
  [" && ", " && cat |& cat", true],
  [" && ", " | (false || true)", true],
  ["; ", " || true", true],
  ["\n", " |& cat", true],
])(
  "uses ordinary operator scope for a heredoc after %j with %j",
  async (join, tail, keepsWrapper) => {
    const wrapper = "bash -c 'python3 - <<PY\nprint(7)\nPY'";
    const control = `${wrapper}${join}cat${tail}`;
    const command = `${wrapper}${join}cat <<DOC${tail}\nouter\nDOC`;
    for (const source of [control, command]) {
      const flow = await analyzeEmbedded(toolProgram("bash"), source);
      assert(flow);
      expect(hasProgramStdinBlock(flow)).toBe(keepsWrapper);
      const tree = buildFlowSourceTree(flow);
      const pieces = buildSourceRenderPieces(tree);
      expect(
        pieces
          .filter((piece) => piece.kind === "rich")
          .map((piece) => [piece.language, piece.sourceText]),
      ).toEqual(keepsWrapper ? [["python", "print(7)\n"]] : []);
      expect(
        pieces
          .map((piece) =>
            piece.kind === "rich" ? piece.sourceText : piece.text,
          )
          .join(""),
      ).toBe(source);
    }
  },
);

it.each([
  [" | ", " |& cat"],
  [" | ", " || true"],
  [" && ", " || true"],
])(
  "suppresses both an earlier wrapper and an interpreter heredoc after %j with %j",
  async (join, tail) => {
    const command = `bash -c "python3 - <<INNER\nprint(1)\nINNER"${join}python3 - <<PY${tail}\nprint(2)\nPY`;
    const flow = await analyzeEmbedded(toolProgram("bash"), command);
    assert(flow);
    const tree = buildFlowSourceTree(flow);
    expect(
      tree.segments.flatMap((segment) =>
        segment.kind === "embed"
          ? [[segment.content.language, segment.content.text]]
          : [],
      ),
    ).toEqual([["text", "print(2)"]]);
    expect(reconstructSource(tree)).toBe(command);
  },
);

it.each(["&", ";;"])("rejects %s inside a heredoc header", async (header) => {
  const source = `python3 - <<PY ${header}\nprint(7)\nPY`;
  await expect(loadParsedShellDocument(source)).resolves.toMatchObject({
    ok: false,
    issue: "error_node",
  });
});

describe("sourceTree projection parser", () => {
  it.each([
    ["delimiter text inside an expansion", ":<<E\n$xE "],
    ["trailing space on the delimiter line", ":<<E\n$x\nE "],
  ])("rejects an incomplete heredoc with %s", async (_label, source) => {
    const parsed = await loadParsedShellDocument(source);
    if (parsed.ok) buildValidatedTree(parsed.document);
    expect(parsed).toMatchObject({
      ok: false,
      reason: "invalid_heredoc",
      issue: "incomplete",
    });
  });

  it.each([
    ["at EOF without a final newline", ":<<E\n$x\nE"],
    ["after a quoted opener", ":<<'E'\n$x\nE\n"],
    ["before CRLF", ":<<E\n$x\nE\r\n"],
  ])("accepts a heredoc terminator %s", async (_label, source) => {
    const tree = await buildLoadedShellSourceTree(source);
    expect(reconstructSource(tree)).toBe(source);
  });

  it.each([
    [
      "two writes",
      "cat > a.md <<'A'\n# a\nA\ncat > b.py <<'B'\nprint(1)\nB",
      [
        ["markdown", "# a"],
        ["python", "print(1)"],
      ],
    ],
    [
      "an interpreter then a write",
      "python3 - <<'B'\nprint(1)\nB\ncat > a.md <<'A'\n# a\nA",
      [
        ["python", "print(1)"],
        ["markdown", "# a"],
      ],
    ],
    [
      "a write then an interpreter",
      "cat > a.md <<'A'\n# a\nA\npython3 - <<'PY'\nprint(1)\nPY",
      [
        ["markdown", "# a"],
        ["python", "print(1)"],
      ],
    ],
  ] as const)(
    "renders both heredocs for %s and reconstructs the source",
    async (_label, source, bodies) => {
      const tree = await buildLoadedShellSourceTree(source);
      expect(
        tree.segments.flatMap((segment) =>
          segment.kind === "embed"
            ? [
                {
                  presentation: segment.presentation,
                  language: segment.content.language,
                  text: segment.content.text,
                  span: segment.span,
                },
              ]
            : [],
        ),
      ).toEqual(
        bodies.map(([language, text]) => {
          const start = source.indexOf(text);
          return {
            presentation: { kind: "rich" },
            language,
            text,
            span: { start, end: start + text.length },
          };
        }),
      );
      expect(reconstructSource(tree)).toBe(source);
    },
  );

  it("rejects two heredocs on the same command line", async () => {
    const parsed = await loadParsedShellDocument(":<<A <<B\na\nA\nb\nB\n");
    expect(parsed).toEqual({
      ok: false,
      reason: "invalid_heredoc",
      issue: "same_line",
      span: { start: 5, end: 8 },
    });
  });

  it("preserves the full source of a 4,000-command && chain", async () => {
    const source = Array(4_000).fill("true").join(" && ");
    const tree = await buildLoadedShellSourceTree(source);

    expect(tree.text).toBe(source);
    expect(reconstructSource(tree)).toBe(source);
  });

  it("reconstructs the full source of a long && chain with redirects", async () => {
    const source = Array.from(
      { length: 4_000 },
      (_, index) => `true >out-${index}`,
    ).join(" && ");
    const tree = await buildLoadedShellSourceTree(source);

    expect(reconstructSource(tree)).toBe(source);
  });

  it("preserves every Python embed and reconstructs a 4,000-command wrapper chain", async () => {
    const payloads = Array.from(
      { length: 4_000 },
      (_, index) => `print(${index})`,
    );
    const source = payloads
      .map((payload) => `python -c '${payload}'`)
      .join(" && ");
    const tree = await buildLoadedShellSourceTree(source);

    const embeds = tree.segments.filter((segment) => segment.kind === "embed");
    expect(
      embeds.map(({ content }) => [content.language, content.text]),
    ).toEqual(payloads.map((payload) => ["python", payload]));
    expect(reconstructSource(tree)).toBe(source);
  });

  it("preserves 4,000 failed Bash payloads as leaves", async () => {
    const source = Array(4_000).fill("bash -c 'if'").join(" && ");
    const tree = await buildLoadedShellSourceTree(source);
    const embeds = tree.segments.filter((segment) => segment.kind === "embed");
    expect(embeds).toHaveLength(4_000);
    expect(
      embeds.every(
        ({ content }) =>
          content.language === "bash" &&
          content.text === "if" &&
          content.segments.length === 1 &&
          content.segments[0]?.kind === "text",
      ),
    ).toBe(true);
    expect(reconstructSource(tree)).toBe(source);
  });

  it("parses at least three nested shell wrapper levels", async () => {
    const command = 'zsh -lc "bash -lc \'sh -c \\"cat README.md\\"\'"';
    const tree = await buildLoadedShellSourceTree(command);

    const level1 = findFirstEmbed(tree.segments);
    assert(level1);
    const level2 = findFirstEmbed(level1.content.segments);
    assert(level2);
    const level3 = findFirstEmbed(level2.content.segments);
    assert(level3);

    expect(tree.language).toBe("bash");
    expect(level1.content.language).toBe("bash");
    expect(level2.content.language).toBe("bash");
    expect(level3.content.language).toBe("bash");
    expect(level1.origin?.attributes?.ownsWholeCommand === true).toBe(true);
    expect(level2.origin?.attributes?.ownsWholeCommand === true).toBe(true);
    expect(level3.origin?.attributes?.ownsWholeCommand === true).toBe(true);
    expect(level3.content.text).toBe("cat README.md");
    expect(tree.text).toBe(command);
  });

  it("preserves raw escaped double-quote payload text and projects decoded quote spans", async () => {
    const command = 'zsh -lc "echo \\"CYDO_SKIP_LOAD_TASKS\\""';
    const tree = await buildLoadedShellSourceTree(command);

    const wrapper = findFirstEmbed(tree.segments);
    assert(wrapper?.projection);

    expect(tree.text).toBe(command);
    expect(tree.text).toContain('\\"CYDO_SKIP_LOAD_TASKS\\"');
    expect(wrapper.content.text).toBe('echo "CYDO_SKIP_LOAD_TASKS"');
    expect(Object.keys(wrapper.projection)).toEqual(["points"]);
    expect(wrapper.projection).not.toHaveProperty("span");

    const quote = wrapper.content.text.indexOf('"CYDO_SKIP_LOAD_TASKS"');
    expect(quote).toBeGreaterThanOrEqual(0);
    if (quote < 0) return;

    const project = prepareEmbedProjection(wrapper)!();
    const parentStart = project(quote);
    const parentEnd = project(quote + 1);
    expect(parentStart).not.toBeNull();
    expect(parentEnd).not.toBeNull();
    if (parentStart === null || parentEnd === null) return;
    expect(tree.text.slice(parentStart, parentEnd)).toBe('\\"');
  });

  it("preserves raw single-quote close/escape/reopen text and projects apostrophe spans", async () => {
    const command = "zsh -lc 'printf '\\''hi'\\'''";
    const tree = await buildLoadedShellSourceTree(command);

    const wrapper = findFirstEmbed(tree.segments);
    assert(wrapper);

    expect(tree.text).toContain("'\\''");
    expect(wrapper.content.text).toBe("printf 'hi'");
    expect(wrapper.content.text.includes("'")).toBe(true);

    const apostrophe = wrapper.content.text.indexOf("'");
    expect(apostrophe).toBeGreaterThanOrEqual(0);
    if (apostrophe < 0) return;

    const project = prepareEmbedProjection(wrapper)!();
    expect(
      tree.text.slice(project(apostrophe)!, project(apostrophe + 1)!),
    ).toBe("'\\''");
  });

  it("parses mixed quoted wrapper payload words and preserves raw source with decoded heredoc body", async () => {
    const command =
      "zsh -lc \"cat <<'EOF'\nheredoc body with \\\"quotes\\\" and \"'$literal\nEOF'";
    const tree = await buildLoadedShellSourceTree(command);

    const wrapperIdx = tree.segments.findIndex((s) => s.kind === "embed");
    expect(wrapperIdx).toBeGreaterThanOrEqual(0);
    if (wrapperIdx < 0) return;
    const wrapper = tree.segments[wrapperIdx];
    expect(wrapper?.kind).toBe("embed");
    if (!wrapper || wrapper.kind !== "embed") return;

    expect(wrapper.origin?.attributes?.quote).toBe("projected");
    expect(wrapper.content.text).toBe(
      "cat <<'EOF'\nheredoc body with \"quotes\" and $literal\nEOF",
    );
    expect(tree.text).toContain('\\"quotes\\" and "\'$literal');

    const heredocIdx = wrapper.content.segments.findIndex(
      (segment) => segment.kind === "embed",
    );
    expect(heredocIdx).toBeGreaterThanOrEqual(0);
    if (heredocIdx < 0) return;
    const heredoc = wrapper.content.segments[heredocIdx];
    expect(heredoc?.kind).toBe("embed");
    if (!heredoc || heredoc.kind !== "embed") return;
    expect(heredoc.content.text).toBe(
      'heredoc body with "quotes" and $literal',
    );
    expect(heredoc.projection).toEqual({
      points: heredoc.projection?.points,
    });
    expect(heredoc.projection).not.toHaveProperty("span");

    const piece = buildSourceRenderPieces(tree).find(
      (piece) =>
        piece.kind === "inline" && piece.highlightSource === heredoc.content,
    );
    expect(piece?.text).toContain('\\"quotes\\" and "\'$literal');
  });

  it("accepts adjacent quoted wrapper fragments as one payload word", async () => {
    const tree = await buildLoadedShellSourceTree("zsh -lc 'cat README.md''x'");
    const wrapper = findFirstEmbed(tree.segments);
    expect(wrapper?.kind).toBe("embed");
    if (!wrapper) return;
    expect(wrapper.content.text).toBe("cat README.mdx");
  });

  it("leaves wrapper payload fragments split by whitespace as shell text", async () => {
    const source = "zsh -lc 'cat README.md' 'x'";
    expectPlainShell(await buildLoadedShellSourceTree(source), source);
  });

  it("leaves unsupported wrapper payload syntax as shell text", async () => {
    const bad = [
      'zsh -lc "cat $HOME/README.md"',
      'zsh -lc "cat `pwd`/README.md"',
      "zsh -lc cat*README.md",
      'bash -lc "echo ok" x',
    ];
    for (const command of bad) {
      const tree = await buildLoadedShellSourceTree(command);
      expectPlainShell(tree, command);
    }
  });

  it("keeps supported outer suffixes outside normalized wrapper embeds", async () => {
    for (const suffix of [";README.md", "|README.md", ">README.md"]) {
      const command = `zsh -lc cat${suffix}`;
      const tree = await buildLoadedShellSourceTree(command);
      const wrapper = findFirstEmbed(tree.segments);
      expect(wrapper?.span).toEqual({ start: 8, end: 11 });
      expect(wrapper?.content.text).toBe("cat");
      expect(tree.text.slice(11)).toBe(suffix);
      expect(tree.text).toBe(command);
    }
  });

  it("parses shell/bash heredoc bodies recursively and keeps markdown/xml heredocs as text nodes", async () => {
    const directBashCommand = "bash <<'EOF'\ncat README.md\nEOF";
    const directBashParsed =
      await buildLoadedShellSourceTree(directBashCommand);
    const directBashHeredoc = findFirstEmbed(directBashParsed.segments);
    expect(directBashHeredoc?.content.language).toBe("bash");

    const shellCommand =
      "cat > /tmp/a/script.sh <<'EOF'\nzsh -lc 'cat README.md'\nEOF";
    const shellParsed = await buildLoadedShellSourceTree(shellCommand);
    const shellHeredoc = findFirstEmbed(shellParsed.segments);
    expect(shellHeredoc?.kind).toBe("embed");
    if (!shellHeredoc) return;
    expect(shellHeredoc.content.language).toBe("bash");
    expect(shellHeredoc.content.text).toBe("zsh -lc 'cat README.md'");
    expect(shellHeredoc.content.segments).toHaveLength(1);
    expect(shellHeredoc.content.segments[0]?.kind).toBe("text");
    expect(shellParsed.text).toBe(shellCommand);

    const shellDocument = await loadParsedShellDocument(shellCommand);
    expect(shellDocument.ok).toBe(true);
    if (shellDocument.ok)
      expect(shellInvocations(shellDocument.document)).toHaveLength(0);

    const markdownCommand = "cat > /tmp/a/output.md <<'EOF'\n# Title\nEOF";
    const markdownParsed = await buildLoadedShellSourceTree(markdownCommand);
    const markdownHeredoc = findFirstEmbed(markdownParsed.segments);
    expect(markdownHeredoc?.content.language).toBe("markdown");
    expect(markdownHeredoc?.content.segments).toHaveLength(1);
    expect(markdownHeredoc?.content.segments[0]?.kind).toBe("text");

    const svgCommand = "cat > /tmp/a/output.svg <<'EOF'\n<svg></svg>\nEOF";
    const svgParsed = await buildLoadedShellSourceTree(svgCommand);
    const svgHeredoc = findFirstEmbed(svgParsed.segments);
    expect(svgHeredoc?.content.language).toBe("xml");
    expect(svgHeredoc?.content.segments).toHaveLength(1);
    expect(svgHeredoc?.content.segments[0]?.kind).toBe("text");
  });

  it("returns null for malformed wrapper projections", async () => {
    const tree = await buildLoadedShellSourceTree("zsh -lc 'cat README.md'");
    const wrapper = findFirstEmbed(tree.segments);
    assert(wrapper);

    const project = prepareEmbedProjection(wrapper)!();
    expect(project(wrapper.content.text.length + 1)).toBeNull();

    const malformedProjectionWrapper: Extract<
      SourceSegment,
      { kind: "embed" }
    > = {
      ...wrapper,
      projection: {
        points: [
          { child: 0, parent: 0 },
          { child: 1, parent: 1 },
        ],
      },
    };
    expect(prepareEmbedProjection(malformedProjectionWrapper)).toBeNull();
  });

  it("supports zero-length wrapper payload projections", async () => {
    const tree = await buildLoadedShellSourceTree('zsh -lc ""');

    const wrapper = findFirstEmbed(tree.segments);
    assert(wrapper);
    expect(wrapper.content.text).toBe("");

    expect(prepareEmbedProjection(wrapper)!()(0)).toBe(wrapper.span.start);
  });

  it.each([
    ["jq -r '.a' f.json", ".a"],
    ["gh api x --jq '.y'", ".y"],
  ])("projects the jq program in %s", async (command, text) => {
    const tree = await buildLoadedShellSourceTree(command);
    const embeds = tree.segments.filter((segment) => segment.kind === "embed");
    expect(embeds).toHaveLength(1);
    const [embed] = embeds;
    assert(embed);
    const start = command.indexOf(text);
    expect(embed.content.language).toBe("jq");
    expect(embed.content.text).toBe(text);
    expect(embed.span).toEqual({ start, end: start + text.length });
  });

  it.each([
    ["sqlite3 db 'SELECT 1'", "sql", "SELECT 1"],
    ["awk -F: '{print $1}' f", "awk", "{print $1}"],

    ["nix eval --impure --expr '1+1'", "nix", "1+1"],
    ["python3 -c 'x' arg", "python", "x"],
    ["perl -0pi -e 's/a/b/' f", "perl", "s/a/b/"],
    ["node -e 'x' a b", "javascript", "x"],
    ["gawk -e '' 'BEGIN{print 3}'", "awk", "BEGIN{print 3}"],
  ])(
    "highlights only the program word in %s",
    async (command, language, text) => {
      const tree = await buildLoadedShellSourceTree(command);
      const embeds = tree.segments.filter(
        (segment) => segment.kind === "embed",
      );
      expect(embeds).toHaveLength(1);
      const [embed] = embeds;
      assert(embed);
      const start = command.indexOf(text);
      expect(embed.content.language).toBe(language);
      expect(embed.content.text).toBe(text);
      expect(embed.span).toEqual({ start, end: start + text.length });
    },
  );

  it("rejects a Nix expression when the command tail is missing", async () => {
    const source = "nix shell --expr '[]' --command";
    expectPlainShell(await buildLoadedShellSourceTree(source), source);
  });

  it("recognizes python -c double-quoted payload as python embed", async () => {
    const tree = await buildLoadedShellSourceTree('python -c "import json"');
    const embed = findFirstEmbed(tree.segments);
    assert(embed);
    expect(embed.content.language).toBe("python");
    expect(embed.content.text).toBe("import json");
    expect(tree.language).toBe("bash");
  });

  it("recognizes python -c single-quoted payload as python embed", async () => {
    const tree = await buildLoadedShellSourceTree("python -c 'print(1)'");
    const embed = findFirstEmbed(tree.segments);
    assert(embed);
    expect(embed.content.language).toBe("python");
    expect(embed.content.text).toBe("print(1)");
  });

  it("recognizes node -e double-quoted payload as javascript embed", async () => {
    const tree = await buildLoadedShellSourceTree('node -e "console.log(1)"');
    const embed = findFirstEmbed(tree.segments);
    assert(embed);
    expect(embed.content.language).toBe("javascript");
    expect(embed.content.text).toBe("console.log(1)");
  });

  it("recognizes ruby -e single-quoted payload as ruby embed", async () => {
    const tree = await buildLoadedShellSourceTree("ruby -e 'puts 42'");
    const embed = findFirstEmbed(tree.segments);
    assert(embed);
    expect(embed.content.language).toBe("ruby");
    expect(embed.content.text).toBe("puts 42");
  });

  it("recognizes python3 -c as python embed (basename alias)", async () => {
    const tree = await buildLoadedShellSourceTree('python3 -c "import sys"');
    const embed = findFirstEmbed(tree.segments);
    assert(embed);
    expect(embed.content.language).toBe("python");
    expect(embed.content.text).toBe("import sys");
  });

  it("does not recognize python script.py as a wrapper (no flag)", async () => {
    const tree = await buildLoadedShellSourceTree("python script.py");
    expect(findFirstEmbed(tree.segments)).toBeNull();
    expect(tree.language).toBe("bash");
  });

  it("does not recognize python -e as a wrapper (wrong flag for python)", async () => {
    const tree = await buildLoadedShellSourceTree("python -e 'whatever'");
    expect(findFirstEmbed(tree.segments)).toBeNull();
  });

  it("does not recognize node -c as a wrapper (wrong flag for node)", async () => {
    const tree = await buildLoadedShellSourceTree("node -c something");
    expect(findFirstEmbed(tree.segments)).toBeNull();
  });

  it("does not recognize unsupported interpreter as a wrapper", async () => {
    const tree = await buildLoadedShellSourceTree('go run -e "..."');
    expect(findFirstEmbed(tree.segments)).toBeNull();
  });

  it("accepts trailing I/O redirections after wrapper payload", async () => {
    const cases: [string, string, string][] = [
      ['python -c "import json" 2>&1', "python", "import json"],
      ["python3 -c 'print(1)' >/dev/null 2>&1", "python", "print(1)"],
      ['node -e "console.log(1)" 2>/dev/null', "javascript", "console.log(1)"],
      ['python -c "\nimport json\n" 2>&1', "python", "\nimport json\n"],
    ];
    for (const [command, language, payload] of cases) {
      const tree = await buildLoadedShellSourceTree(command);
      const embed = findFirstEmbed(tree.segments);
      assert(embed);
      expect(embed.content.language).toBe(language);
      expect(embed.content.text).toBe(payload);
    }
  });

  it("does not recurse into non-shell interpreter wrapper payloads", async () => {
    // python payload looks like a shell wrapper but must not be recursed into
    const tree = await buildLoadedShellSourceTree(
      "python -c 'bash -c \"echo hi\"'",
    );
    const embed = findFirstEmbed(tree.segments);
    assert(embed);
    expect(embed.content.language).toBe("python");
    // The child is a leaf — its segments should be a single text segment, not another embed
    expect(embed.content.segments).toHaveLength(1);
    expect(embed.content.segments[0]?.kind).toBe("text");
  });

  it("keeps the compound heredoc header and trailing pipeline parent-owned", async () => {
    const command =
      "cd /tmp && python3 - <<'EOF'\nprint(1)\nEOF\ngit diff | cat";
    const tree = await buildLoadedShellSourceTree(command);

    expect(tree.text).toBe(command);
    expect(tree.text.length).toBe(56);
    expect(tree.segments.map((segment) => segment.span)).toEqual([
      { start: 0, end: 29 },
      { start: 29, end: 37 },
      { start: 37, end: 56 },
    ]);
    const heredoc = findFirstEmbed(tree.segments);
    expect(heredoc?.origin?.construct).toBe("heredoc-body");
    expect(heredoc?.content.language).toBe("python");
    expect(heredoc?.content.text).toBe("print(1)");
    expect(tree.text.slice(0, 29)).toContain("cd /tmp &&");
    expect(tree.text.slice(37)).toBe("\nEOF\ngit diff | cat");
  });

  it("recognizes an env-prefixed heredoc by its effective interpreter", async () => {
    const command = "env FOO=1 python3 - <<EOF\nprint(1)\nEOF";
    const tree = await buildLoadedShellSourceTree(command);

    const embed = findFirstEmbed(tree.segments);
    expect(embed?.content.language).toBe("python");
    expect(embed?.content.text).toBe("print(1)");
    expect(tree.text).toBe(command);
    expect(tree.text.slice(0, embed?.span.start ?? 0)).toBe(
      "env FOO=1 python3 - <<EOF\n",
    );
  });

  it("keeps shell prefixes and suffix redirects outside inline payload embeds", async () => {
    const cases = [
      [
        "cd /tmp && python3 -c 'print(1)'",
        "python",
        "print(1)",
        "cd /tmp && python3 -c '",
        "'",
      ],
      [
        "env FOO=1 node -e 'console.log(1)' 2>/dev/null",
        "javascript",
        "console.log(1)",
        "env FOO=1 node -e '",
        "' 2>/dev/null",
      ],
    ] as const;

    for (const [command, language, payload, prefix, suffix] of cases) {
      const tree = await buildLoadedShellSourceTree(command);
      const embed = findFirstEmbed(tree.segments);
      expect(embed?.content.language).toBe(language);
      expect(embed?.content.text).toBe(payload);
      expect(tree.text).toBe(command);
      expect(tree.text.slice(0, embed?.span.start ?? 0)).toBe(prefix);
      expect(tree.text.slice(embed?.span.end ?? command.length)).toBe(suffix);
    }
  });

  it("rejects variable descriptors across line continuations", async () => {
    for (const source of [
      "cat {fd}\\\n>out",
      "cat {fd}\\\r\n>out",
      "cat >a {fd}\\\n>/tmp/output.py <<EOF\nprint(1)\nEOF",
      "cat >a {fd}\\\r\n>/tmp/output.py <<EOF\r\nprint(1)\r\nEOF",
      "{fd}\\\n>out echo hi",
      "{fd}\\\r\n>out echo hi",
      "{fd}\\\n>out bash -c 'echo hi'",
      "{fd}\\\r\n>out bash -c 'echo hi'",
      "{a}\\\n>one {b}\\\n>two echo hi",
    ])
      await expect(loadParsedShellDocument(source)).resolves.toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "error_node",
      });

    for (const source of ["cat {fd} \\\n>out", "cat {fd} \\\r\n>out"]) {
      const tree = await buildLoadedShellSourceTree(source);
      expect(reconstructSource(tree)).toBe(source);
      expect(findFirstEmbed(tree.segments)).toBeNull();
    }
  });

  it("rejects recovered prefix words from every redirect channel", async () => {
    for (const [source] of [
      [
        "{fd}\\\n>one echo >two bash -c 'echo hi'",
        "echo",
        ["bash", "-c", "echo hi"],
      ],
      ["{fd}\\\n>&- echo hi", "echo", ["hi"]],
      ["{fd}\\\n<&- echo hi", "echo", ["hi"]],
      [
        "{fd}\\\r\n>one echo >two bash -c 'echo hi'",
        "echo",
        ["bash", "-c", "echo hi"],
      ],
      ["{fd}\\\r\n>&- echo hi", "echo", ["hi"]],
      ["{fd}\\\r\n<&- echo hi", "echo", ["hi"]],
    ] as const)
      await expect(loadParsedShellDocument(source)).resolves.toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "error_node",
      });

    for (const source of [
      "{a}\\\n>one {b} \\\n>two cat >/tmp/output.py <<EOF\nprint(1)\nEOF",
      "{a}\\\r\n>one {b} \\\r\n>two cat >/tmp/output.py <<EOF\r\nprint(1)\r\nEOF",
    ])
      await expect(loadParsedShellDocument(source)).resolves.toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "error_node",
      });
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
      await expect(loadParsedShellDocument(source)).resolves.toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "error_node",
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
          await expect(loadParsedShellDocument(source)).resolves.toMatchObject({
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
      await expect(loadParsedShellDocument(source)).resolves.toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "error_node",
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
              await expect(
                loadParsedShellDocument(source),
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
              await expect(
                loadParsedShellDocument(source),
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

  it("preserves valid empty atomic-close continuations and separated argv", async () => {
    const descriptors = ["", "2", "{fd}"] as const;
    const operators = [">&-", "<&-"] as const;
    const lineEndings = ["\n", "\r\n"] as const;

    for (const descriptor of descriptors) {
      for (const operator of operators) {
        for (const lineEnding of lineEndings) {
          for (const suffix of ["", " argv"] as const) {
            const source = `: ${descriptor}${operator}\\${lineEnding}""${suffix}`;
            const parsed = await loadParsedShellDocument(source);
            expect(parsed, source).toMatchObject({ ok: false });
          }
        }
      }
    }
  });

  it("selects sibling wrapper embeds and leaves their separators raw", async () => {
    const command = "python3 -c 'print(1)' && node -e 'console.log(2)'";
    const tree = await buildLoadedShellSourceTree(command);

    const embeds = tree.segments.filter(
      (segment): segment is Extract<SourceSegment, { kind: "embed" }> =>
        segment.kind === "embed",
    );
    expect(embeds).toHaveLength(2);
    expect(embeds.map((embed) => embed.content.text)).toEqual([
      "print(1)",
      "console.log(2)",
    ]);
    expect(tree.text.slice(embeds[0]!.span.end, embeds[1]!.span.start)).toBe(
      "' && node -e '",
    );
    expect(tree.text).toBe(command);
  });

  it("renders a Python wrapper inside a Bash wrapper", async () => {
    const command = "bash -lc \"python3 -c 'print(1)'\"";
    const tree = await buildLoadedShellSourceTree(command);
    expect(tree.text).toBe(command);
    const outer = findFirstEmbed(tree.segments);
    expect(outer?.content.text).toBe("python3 -c 'print(1)'");
    assert(outer);
    expect(outer.origin?.attributes?.ownsWholeCommand === true).toBe(true);
    expect(
      outer.content.segments.some(
        (segment) =>
          segment.kind === "embed" && segment.content.language === "python",
      ),
    ).toBe(true);
  });

  it("preserves BMP and astral characters through wrapper projections", async () => {
    const command = 'python3 -c "print(中, \\"😀\\")"';
    const tree = await buildLoadedShellSourceTree(command);
    const embed = findFirstEmbed(tree.segments);
    assert(embed);
    expect(embed.content.text).toBe('print(中, "😀")');
    expect(tree.text).toBe(command);
    const emoji = embed.content.text.indexOf("😀");
    const project = prepareEmbedProjection(embed)!();
    expect([project(emoji), project(emoji + "😀".length)]).toEqual([
      command.indexOf("😀"),
      command.indexOf("😀") + "😀".length,
    ]);
  });

  it("preserves CRLF offsets through wrapper projections", async () => {
    const command = 'python3 -c "print(1)\r\n"';
    const tree = await buildLoadedShellSourceTree(command);

    const embed = findFirstEmbed(tree.segments);
    assert(embed);
    expect(embed.content.text).toBe("print(1)\r\n");
    expect(tree.text).toBe(command);

    const project = prepareEmbedProjection(embed)!();
    expect([project(0), project(embed.content.text.length)]).toEqual([
      command.indexOf("print"),
      command.lastIndexOf('"'),
    ]);
  });

  it("marks only whole-command Bash wrappers for semantic unwrapping", async () => {
    const positive = [
      "zsh -lc 'cat README.md'",
      "env FOO=1 zsh -lc 'cat README.md'",
      "zsh -lc 'cat README.md' 2>/dev/null",
      "zsh -lc \"bash -lc 'cat README.md'\"",
    ];
    for (const command of positive) {
      const tree = await buildLoadedShellSourceTree(command);
      const wrapper = findFirstEmbed(tree.segments);
      assert(wrapper);
      expect(isShellCommandWrapperEmbed(wrapper)).toBe(true);
      expect(wrapper.origin?.attributes?.ownsWholeCommand === true).toBe(true);
      expect(wrapper.origin?.attributes?.ownsWholeCommand).toBe(true);
    }

    const negative = [
      "cd /tmp && zsh -lc 'cat README.md'",
      "echo before && zsh -lc 'cat README.md'",
      "zsh -lc 'cat README.md' && echo after",
      "echo before | zsh -lc 'cat README.md'",
      "zsh -lc 'cat README.md' | cat",
      "zsh -lc 'cat README.md';",
      "zsh -lc 'cat README.md'; echo after",
      "zsh -lc 'cat README.md'\necho after",
      ">prefix zsh -lc 'cat README.md'",
    ];
    for (const command of negative) {
      const tree = await buildLoadedShellSourceTree(command);
      const wrapper = tree.segments.find(
        (segment): segment is Extract<SourceSegment, { kind: "embed" }> =>
          segment.kind === "embed" && isShellCommandWrapperEmbed(segment),
      );
      assert(wrapper);
      expect(wrapper.origin?.attributes?.ownsWholeCommand === true).toBe(false);
      expect(wrapper.origin?.attributes?.ownsWholeCommand).toBe(false);
      expect(tree.text).toBe(command);
    }
  });

  it("keeps a parsed Bash child with a dynamic wrapper and preserves its sibling", async () => {
    const command = "bash -c 'zsh -lc \"cat $HOME/README.md\"'";
    const siblingCommand = `${command} && python3 -c 'print(1)'`;
    for (const source of [command, siblingCommand]) {
      const tree = await buildLoadedShellSourceTree(source);
      expectBashLeaf(tree, 'zsh -lc "cat $HOME/README.md"');
      expect(
        tree.segments.flatMap((segment) =>
          segment.kind === "embed" ? [segment.content.language] : [],
        ),
      ).toEqual(source === command ? ["bash"] : ["bash", "python"]);
      expect(reconstructSource(tree)).toBe(source);
    }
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
    "keeps the heredoc as plain text after a leading opaque %s",
    async (_label, source) => {
      const tree = await buildLoadedShellSourceTree(source);
      expect(findFirstEmbed(tree.segments)).toMatchObject({
        content: { language: "text", text: "body" },
      });
      expect(reconstructSource(tree)).toBe(source);
    },
  );

  it("fails fast on a malformed opaque unit", async () => {
    const source = "if true; then echo x; fi";
    const loaded = await loadParsedShellDocument(source);
    expect(loaded.ok, source).toBe(true);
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
    ] as const)
      expect(
        () =>
          buildValidatedTree({
            ...loaded.document,
            program: { ...loaded.document.program, children: [unit] },
          }),
        label,
      ).toThrow("parsed shell document invariant:");
  });

  it("throws when a trailing wrapper redirect is missing from owner forward IDs", async () => {
    const loaded = await loadParsedShellDocument(
      "zsh -lc 'cat README.md' >/tmp/output.log",
    );
    expect(loaded.ok).toBe(true);
    if (!loaded.ok) return;
    const redirect = loaded.document.redirects.find(
      (candidate) => candidate.kind === "file",
    );
    expect(redirect?.kind).toBe("file");
    if (!redirect) return;

    expect(() =>
      buildValidatedTree({
        ...loaded.document,
        commands: loaded.document.commands.map((command) =>
          command.id === redirect.ownerId
            ? { ...command, redirectIds: [] }
            : command,
        ),
      }),
    ).toThrow("parsed shell document invariant: redirect owner membership");
  });

  it("throws on impossible normalized redirect identities", async () => {
    const wrapperLoaded = await loadParsedShellDocument(
      "zsh -lc 'cat README.md' 2>/dev/null",
    );
    expect(wrapperLoaded.ok).toBe(true);
    if (!wrapperLoaded.ok) return;
    const wrapperRedirect = wrapperLoaded.document.redirects.find(
      (redirect) => redirect.kind === "file",
    );
    expect(wrapperRedirect?.kind).toBe("file");
    if (!wrapperRedirect) return;

    expect(() =>
      buildValidatedTree({
        ...wrapperLoaded.document,
        redirects: [{ ...wrapperRedirect, ownerId: 99 }],
      }),
    ).toThrow("parsed shell document invariant: command id");
    expect(() =>
      buildValidatedTree({
        ...wrapperLoaded.document,
        redirects: [{ ...wrapperRedirect, id: 99 }],
      }),
    ).toThrow("parsed shell document invariant: redirect id");

    const heredocLoaded = await loadParsedShellDocument(
      "python3 - <<EOF\nx\nEOF",
    );
    expect(heredocLoaded.ok).toBe(true);
    if (!heredocLoaded.ok) return;
    const heredocRedirect = heredocLoaded.document.redirects.find(
      (redirect) => redirect.kind === "heredoc",
    );
    expect(heredocRedirect?.kind).toBe("heredoc");
    if (!heredocRedirect) return;

    expect(() =>
      buildValidatedTree({
        ...heredocLoaded.document,
        redirects: [{ ...heredocRedirect, ownerId: 99 }],
      }),
    ).toThrow("parsed shell document invariant: command id");
    expect(() =>
      buildValidatedTree({
        ...heredocLoaded.document,
        redirects: [{ ...heredocRedirect, id: 99 }],
      }),
    ).toThrow("parsed shell document invariant: heredoc redirect id");

    const catLoaded = await loadParsedShellDocument(
      "cat >output.md <<EOF\nbody\nEOF",
    );
    expect(catLoaded.ok).toBe(true);
    if (!catLoaded.ok) return;
    const catRedirect = catLoaded.document.redirects.find(
      (redirect) => redirect.kind === "heredoc",
    );
    expect(catRedirect?.kind).toBe("heredoc");
    if (!catRedirect) return;
    expect(() =>
      buildValidatedTree({
        ...catLoaded.document,
        redirects: catLoaded.document.redirects.map((redirect) =>
          redirect.id === catRedirect.id
            ? { ...catRedirect, ownerId: 99 }
            : redirect,
        ),
      }),
    ).toThrow("parsed shell document invariant: command id");
    expect(() =>
      buildValidatedTree({
        ...catLoaded.document,
        redirects: catLoaded.document.redirects.map((redirect) =>
          redirect.id === catRedirect.id
            ? { ...catRedirect, id: 99 }
            : redirect,
        ),
      }),
    ).toThrow("parsed shell document invariant: heredoc redirect id");
  });

  it("validates redirect ownership even when env is unsupported", async () => {
    const loaded = await loadParsedShellDocument(
      "env -i cat README.md >/tmp/output.log",
    );
    expect(loaded.ok).toBe(true);
    if (!loaded.ok) return;
    expectPlainShell(
      buildValidatedTree(loaded.document),
      loaded.document.source,
    );
    const redirect = loaded.document.redirects[0];
    if (redirect === undefined) throw new Error("test redirect missing");
    expect(() =>
      buildValidatedTree({
        ...loaded.document,
        commands: loaded.document.commands.map((command) =>
          command.id === redirect.ownerId
            ? { ...command, redirectIds: [] }
            : command,
        ),
      }),
    ).toThrow("parsed shell document invariant: redirect owner membership");
  });

  it("validates redirect provenance before SourceTree candidate selection", async () => {
    const ordinaryLoaded = await loadParsedShellDocument(
      "cat README.md >/tmp/out4",
    );
    expect(ordinaryLoaded.ok).toBe(true);
    if (!ordinaryLoaded.ok) return;
    const ordinaryRedirect = ordinaryLoaded.document.redirects[0];
    if (ordinaryRedirect === undefined)
      throw new Error("test ordinary redirect missing");
    expect(() =>
      buildValidatedTree({
        ...ordinaryLoaded.document,
        commands: ordinaryLoaded.document.commands.map((command) =>
          command.id === ordinaryRedirect.ownerId
            ? { ...command, redirectIds: [] }
            : command,
        ),
      }),
    ).toThrow("parsed shell document invariant: redirect owner membership");

    const inlineLoaded = await loadParsedShellDocument(
      "python3 -c 'print(1)' >/tmp/out3",
    );
    expect(inlineLoaded.ok).toBe(true);
    if (!inlineLoaded.ok) return;
    const inlineRedirect = inlineLoaded.document.redirects[0];
    assert(inlineRedirect);
    expect(() =>
      buildValidatedTree({
        ...inlineLoaded.document,
        redirects: [{ ...inlineRedirect, id: 99 }],
      }),
    ).toThrow("parsed shell document invariant: redirect id");
  });

  it("uses the effective stdout file redirect for non-interpreter heredocs", async () => {
    const body = "print(1)";
    const cases = [
      ["cat", ">/tmp/output.py", "python"],
      ["cat", ">>/tmp/output.py", "python"],
      ["cat", ">|/tmp/output.py", "python"],
      ["cat", "1>/tmp/output.py", "python"],
      ["cat", "1>>/tmp/output.py", "python"],
      ["cat", "1>|/tmp/output.py", "python"],
      ["cat", "2>/tmp/output.py", "text"],
      ["cat", ">/tmp/output.py 2>/tmp/error", "python"],
      ["cat", "2>/tmp/error >/tmp/output.py", "python"],
      ["cat", "&>/tmp/output.py", "python"],
      ["cat", "&>>/tmp/output.py", "python"],
      ["cat", "&>/tmp/output.py 2>/tmp/error", "python"],
      ["cat", "2>/tmp/error &>/tmp/output.py", "python"],
      ["cat", ">/tmp/output.txt >/tmp/output.py", "text"],
      ["cat", ">/tmp/output.py 1>&2", "text"],
      ["cat", ">$OUTPUT.py", "text"],
      ["cat", ">$OUTPUT >/tmp/output.py", "text"],
      ["cat", '2>/tmp/output.py 1>&"02"', "python"],
      ["cat", "2>/tmp/output.py 1>&'0'2", "python"],
      ["cat", '2>/tmp/output.py >&"02"', "python"],
      ["cat", '3>/tmp/output.py 4<&"03" 1>&4', "python"],
      ["cat", '>"2"', "text"],
      ["cat", ">>'03'", "text"],
      ["cat", '>|"000"', "text"],
      ["cat", '&>"2"', "text"],
      ["cat", "&>>'03'", "text"],
      ["tee", ">/tmp/output.py", "python"],
      ["/usr/bin/cat", ">/tmp/output.py", "python"],
      ["cat", ">&/tmp/output.py", "python"],
      ["cat", "2>/tmp/output.py 1>&2", "python"],
      ["cat", "&>/tmp/output.py 1>&2", "text"],
      ["cat", "1>&2 2>/tmp/output.py", "text"],
      ["cat", "2>/tmp/output.py >&2", "python"],
      ["cat", "3>/tmp/output.py 1>&3", "python"],
      ["cat", ">/tmp/output.py 2>&1 1>&2", "text"],
      ["cat", ">&/tmp/output.py 1>/tmp/final.md", "text"],
      ["cat", "1>&/tmp/output.py", "python"],
      ["cat", "3>/tmp/output.py 3</tmp/input 1>&3", "text"],
      ["cat", "3>/tmp/output.py 4<&3 1>&4", "python"],
      ["cat", "2>$OUTPUT 1>&2", "text"],
    ] as const;
    for (const [owner, redirects, language] of cases) {
      const source = `${owner} ${redirects} <<EOF\n${body}\nEOF`;
      const tree = await buildLoadedShellSourceTree(source);
      const embed = findFirstEmbed(tree.segments);
      expect(embed?.content.language, `${owner} ${redirects}`).toBe(language);
      expect(embed?.content.text).toBe(body);
      expect(tree.text).toBe(source);
      expect(reconstructSource(tree)).toBe(source);
    }
    const dynamicOwner = `"$CAT" >/tmp/output.py <<EOF\n${body}\nEOF`;
    const dynamicParsed = await buildLoadedShellSourceTree(dynamicOwner);
    expect(findFirstEmbed(dynamicParsed.segments)?.content.language).toBe(
      "text",
    );
  });

  it("requires a cat heredoc to remain the effective stdin for output language", async () => {
    const body = "print(1)";
    const cases = [
      ["cat >output.py <<EOF\nprint(1)\nEOF", "python"],
      ["cat >output.py 2<<EOF\nprint(1)\nEOF", "text"],
      ["cat >output.py 1<&0 <<EOF\nprint(1)\nEOF", "text"],
      ["cat >output.py <<EOF <in\nprint(1)\nEOF", "text"],
      ["cat >output.py <in <<EOF\nprint(1)\nEOF", "python"],
    ] as const;

    for (const [source, language] of cases) {
      const tree = await buildLoadedShellSourceTree(source);
      const embed = findFirstEmbed(tree.segments);
      expect(embed?.content.language, source).toBe(language);
      expect(embed?.content.text, source).toBe(body);
      expect(reconstructSource(tree), source).toBe(source);
    }

    await expect(
      loadParsedShellDocument("cat >output.py {fd}<<EOF\nprint(1)\nEOF"),
    ).resolves.toMatchObject({
      ok: false,
      reason: "unsafe_shell_syntax",
      issue: "error_node",
    });

    for (const source of [
      "cat >output.py 0<&1 <<EOF\nprint(1)\nEOF",
      "cat >output.py 0<&- <<EOF\nprint(1)\nEOF",
    ])
      await expect(
        loadParsedShellDocument(source),
        source,
      ).resolves.toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
      });
  });

  it("validates command and descriptor provenance before building a SourceTree", async () => {
    const multiCommand = await loadParsedShellDocument(
      "echo hi; cat README.md",
    );
    expect(multiCommand.ok).toBe(true);
    if (!multiCommand.ok) return;
    const [firstUnit, secondUnit] = multiCommand.document.program.children;
    const [echoCommand, catCommand] = multiCommand.document.commands;
    if (
      firstUnit?.kind !== "command" ||
      secondUnit?.kind !== "command" ||
      echoCommand === undefined ||
      catCommand === undefined
    )
      throw new Error("test command units are incomplete");
    expect(() =>
      buildValidatedTree({
        ...multiCommand.document,
        program: {
          ...multiCommand.document.program,
          children: [
            { ...firstUnit, commandId: secondUnit.commandId },
            secondUnit,
          ],
        },
      }),
    ).toThrow("parsed shell document invariant: command unit references");
    expect(() =>
      buildValidatedTree({
        ...multiCommand.document,
        commands: [{ ...echoCommand, name: catCommand.name }, catCommand],
      }),
    ).toThrow("parsed shell document invariant: command name span");
    expect(() =>
      buildValidatedTree({
        ...multiCommand.document,
        commands: [
          { ...echoCommand, arguments: [catCommand.arguments[0]!] },
          catCommand,
        ],
      }),
    ).toThrow("parsed shell document invariant: command argument span");

    const narrowed = await loadParsedShellDocument("cat README.md >out");
    expect(narrowed.ok).toBe(true);
    if (!narrowed.ok) return;
    const narrowedCommand = narrowed.document.commands[0];
    if (narrowedCommand === undefined)
      throw new Error("test narrowed command is incomplete");
    expect(() =>
      buildValidatedTree({
        ...narrowed.document,
        commands: [
          {
            ...narrowedCommand,
            span: {
              start: narrowedCommand.span.start,
              end: narrowedCommand.name.rawSpan.end,
            },
          },
        ],
      }),
    ).toThrow("parsed shell document invariant: command argument span");

    const numeric = await loadParsedShellDocument("cat 12>out");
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
    expect(() =>
      buildValidatedTree({
        ...numeric.document,
        redirects: [
          {
            ...numericRedirect,
            descriptor: { ...numericDescriptor, value: "1" },
          },
        ],
      }),
    ).toThrow("parsed shell document invariant: redirect descriptor value");
  });

  it("fails fast when a sole command unit stops before its argument", async () => {
    const source = "cat README.md";
    expect(source).toHaveLength(13);
    const loaded = await loadParsedShellDocument(source);
    expect(loaded.ok, source).toBe(true);
    if (!loaded.ok) return;
    const [unit] = loaded.document.program.children;
    if (
      loaded.document.program.children.length !== 1 ||
      unit?.kind !== "command" ||
      unit.span.end !== 13
    )
      throw new Error("test sole command unit is incomplete");

    expect(() =>
      buildValidatedTree({
        ...loaded.document,
        program: {
          ...loaded.document.program,
          children: [{ ...unit, span: { ...unit.span, end: 12 } }],
        },
      }),
    ).toThrow("parsed shell document invariant:");
  });

  it("throws when a synthetic marker hides an ordinary command argument", async () => {
    const source = "cat REVIEW-SYNTHETIC.md";
    const loaded = await loadParsedShellDocument(source);
    expect(loaded.ok, source).toBe(true);
    if (!loaded.ok) return;
    const command = loaded.document.commands[0];
    const argument = command?.arguments[0];
    const unit = loaded.document.program.children[0];
    if (
      loaded.document.commands.length !== 1 ||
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

    const corruptions = [
      {
        label: "ordinary argument marked synthetic",
        document: {
          ...loaded.document,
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
          ...loaded.document,
          commands: [
            {
              ...command,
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
    for (const corruption of corruptions)
      expect(
        () => buildValidatedTree(corruption.document),
        corruption.label,
      ).toThrow("parsed shell document invariant:");
  });

  it("validates redirect components and heredoc header anchors before building a SourceTree", async () => {
    const loadDocument = async (source: string) => {
      const loaded = await loadParsedShellDocument(source);
      expect(loaded.ok, source).toBe(true);
      if (!loaded.ok)
        throw new Error(
          `expected normalized document: ${source}: ${loaded.reason}`,
        );
      return loaded.document;
    };
    const expectInvariant = (
      document: Awaited<ReturnType<typeof loadDocument>>,
    ) => {
      expect(() => buildValidatedTree(document)).toThrow(
        "parsed shell document invariant:",
      );
    };

    const quotedDestination = await loadDocument(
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
    expectInvariant({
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
    });

    const descriptorDestination = await loadDocument(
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
    expectInvariant({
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
    });

    const headerCases = [
      {
        source: "cd /tmp && python3 - <<EOF\nbody\nEOF",
        headerStart: (source: string) => source.indexOf("python3"),
      },
      {
        source: "mkdir output\ncat <<EOF\nbody\nEOF",
        headerStart: (source: string) => source.indexOf("mkdir"),
      },
      {
        source: "cat <<EOF\nbody\nEOF",
        headerStart: (source: string) => source.indexOf("<<"),
      },
    ] as const;
    for (const testCase of headerCases) {
      const document = await loadDocument(testCase.source);
      const heredoc = document.redirects.find(
        (redirect) => redirect.kind === "heredoc",
      );
      if (heredoc === undefined)
        throw new Error("test heredoc redirect is missing");
      const headerStart = testCase.headerStart(testCase.source);
      if (headerStart < 0 || heredoc.headerSpan.start === headerStart)
        throw new Error("test heredoc anchor is incomplete");
      expectInvariant({
        ...document,
        redirects: document.redirects.map((redirect) =>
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

  it("throws for a file redirect payload transplanted from its later sibling", async () => {
    const source = "cat >out.py 2>err.log <<EOF\nprint(1)\nEOF";
    const loaded = await loadParsedShellDocument(source);
    expect(loaded.ok, source).toBe(true);
    if (!loaded.ok) return;
    const [firstRedirect, secondRedirect] = loaded.document.redirects;
    if (
      firstRedirect?.kind !== "file" ||
      secondRedirect?.kind !== "file" ||
      firstRedirect.destination === null ||
      secondRedirect.destination === null
    )
      throw new Error("test paired file redirects are incomplete");
    const secondDestination = secondRedirect.destination;

    expect(() =>
      buildValidatedTree({
        ...loaded.document,
        redirects: loaded.document.redirects.map((redirect) =>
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
      }),
    ).toThrow("parsed shell document invariant:");
  });

  it("throws for co-mutated redirected-statement and heredoc header starts", async () => {
    const source =
      "mkdir -p output\n# neighboring trivia\ncat >out.py <<EOF\nprint(1)\nEOF";
    const loaded = await loadParsedShellDocument(source);
    expect(loaded.ok, source).toBe(true);
    if (!loaded.ok) return;
    const [firstUnit, secondUnit] = loaded.document.program.children;
    const heredoc = loaded.document.redirects.find(
      (redirect) => redirect.kind === "heredoc",
    );
    const commentStart = source.indexOf("# neighboring trivia");
    if (
      loaded.document.program.children.length !== 2 ||
      firstUnit?.kind !== "command" ||
      secondUnit?.kind !== "redirected_statement" ||
      heredoc === undefined ||
      commentStart < 0 ||
      secondUnit.span.start <= commentStart ||
      heredoc.headerSpan.start <= commentStart
    )
      throw new Error("test redirected statement header is incomplete");

    expect(() =>
      buildValidatedTree({
        ...loaded.document,
        program: {
          ...loaded.document.program,
          children: [
            firstUnit,
            {
              ...secondUnit,
              span: { ...secondUnit.span, start: commentStart },
            },
          ],
        },
        redirects: loaded.document.redirects.map((redirect) =>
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
      }),
    ).toThrow("parsed shell document invariant:");
  });

  it("keeps sibling redirects out of a heredoc owner's language policy", async () => {
    const command = "echo before >/tmp/other.py; cat <<EOF\nprint(1)\nEOF";
    const tree = await buildLoadedShellSourceTree(command);
    const embed = tree.segments.find(
      (segment) =>
        segment.kind === "embed" &&
        segment.origin?.construct === "heredoc-body",
    );
    assert(embed?.kind === "embed");
    expect(embed.content.language).toBe("text");
    expect(tree.text).toBe(command);
  });

  it("rejects adjacent fd-zero output redirects and keeps failed Bash children as leaves", async () => {
    for (const source of [
      "cat 0>/tmp/output.py <<EOF\nprint(1)\nEOF",
      "cat 01>/tmp/output.py <<EOF\nprint(1)\nEOF",
      "cat 0<<EOF\nprint(1)\nEOF",
      "cat >a 0>/tmp/output.py <<EOF\nprint(1)\nEOF",
      "cat >a 0>&1",
      "cat >a 0<&1",
      "cat >a 01>/tmp/output.py",
      "cat >a 0>/tmp/output.py 1>&2",
    ]) {
      const parsed = await loadParsedShellDocument(source);
      expect(parsed, source).toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
      });
    }

    const source = "bash -c 'cat >a 0>/tmp/output.py'";
    const tree = await buildLoadedShellSourceTree(source);
    expectBashLeaf(tree, "cat >a 0>/tmp/output.py");
    expect(reconstructSource(tree)).toBe(source);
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
      const parsed = await loadParsedShellDocument(source);
      expect(parsed, source).toMatchObject({
        ok: false,
        reason: "unsafe_shell_syntax",
      });
    }
  });

  it("keeps a whitespace boundary before a continuation numeric argument", async () => {
    for (const source of ["cat >a 0 \\\n>out", "cat >a 0 \\\r\n>out"]) {
      const tree = await buildLoadedShellSourceTree(source);
      expect(tree.text).toBe(source);
      expect(reconstructSource(tree)).toBe(source);
      expect(findFirstEmbed(tree.segments)).toBeNull();
    }
  });

  it("keeps bare atomic close suffix arguments out of redirect destinations", async () => {
    for (const source of ["cat >&- x", "cat <&- x"] as const) {
      const parsed = await loadParsedShellDocument(source);
      expect(parsed.ok, source).toBe(false);
    }

    const wrapperSource = "bash -c 'echo x' >&- x";
    const wrapper = await loadParsedShellDocument(wrapperSource);
    expect(wrapper).toMatchObject({
      ok: false,
      reason: "unsafe_shell_syntax",
      issue: "error_node",
    });
  });
});

describe("heredoc routing", () => {
  const body = "\n# Title\n- a\nEOF";

  it.each([
    ["cat", "cat >note.md <<'EOF'", "markdown"],
    ["assigned-cat", "X=1 cat >note.md <<'EOF'", "markdown"],
    ["cat-stdin-operand", "cat - >note.md <<'EOF'", "markdown"],
    ["cat-file-operand", "cat a >note.md <<'EOF'", "text"],
    ["cat-overflow-operand", "cat 2147483648>out.md <<'EOF'", "text"],
    ["cat-null", "cat >/dev/null <<'EOF'", "text"],
    ["cat-stderr", "cat <<'EOF' >&2", "text"],
    ["cat-stderr-file", "cat 2>note.md 1>&2 <<'EOF'", "markdown"],
    ["cat-stderr-late-file", "cat 1>&2 2>note.md <<'EOF'", "text"],
    ["tee", "tee note.md >/dev/null <<'EOF'", "markdown"],
    ["tee-assigned", "X=1 tee note.md >/dev/null <<'EOF'", "markdown"],
    ["tee-append", "tee -a note.md 1>/dev/null <<'EOF'", "markdown"],
    ["tee-clobber-null", "tee note.md >|/dev/null <<'EOF'", "markdown"],
    ["tee-conflict", "tee note.md other.py >/dev/null <<'EOF'", "text"],
    ["tee-consensus", "tee note.md other.md >/dev/null <<'EOF'", "markdown"],
    ["tee-stdout-conflict", "tee note.md >other.py <<'EOF'", "text"],
    [
      "tee-untyped-other",
      "tee note.md other.txt >/dev/null <<'EOF'",
      "markdown",
    ],
    [
      "tee-dynamic-other",
      "tee note.md \"$TARGET\" >/dev/null <<'EOF'",
      "markdown",
    ],
    ["tee-json", "tee out.json >/dev/null <<'EOF'", "json"],
    ["tee-python", "tee out.py >/dev/null <<'EOF'", "python"],
    ["tee-bash", "tee out.sh >/dev/null <<'EOF'", "bash"],
    ["tee-yaml", "tee out.yaml >/dev/null <<'EOF'", "yaml"],
    ["python-program", "python <<'EOF'", "python"],
    ["tee-append-f", "tee -a f.md 1>/dev/null <<'EOF'", "markdown"],
    ["tee-no-operand", "tee >f.py <<'EOF'", "python"],
    ["tee-conflict-f", "tee a.md b.py >/dev/null <<'EOF'", "text"],
    ["tee-untyped-f", "tee a.md log.txt >/dev/null <<'EOF'", "markdown"],
    ["cat-file-f", "cat a >f.md <<'EOF'", "text"],
    ["cat-stdin-f", "cat - >f.md <<'EOF'", "markdown"],
    ["cat-option-f", "cat -n >f.md <<'EOF'", "text"],
    ["cat-dup-python", "cat 2>f.py 1>&2 <<'EOF'", "python"],
    ["cat-dup-python-late", "cat 1>&2 2>f.py <<'EOF'", "text"],
    ["tee-assigned-f", "X=1 tee f.md >/dev/null <<'EOF'", "markdown"],
    ["cd-cat", "cd d && cat >f.md <<'EOF'", "markdown"],
    ["cat-svg", "cat >x.svg <<'EOF'", "xml"],
    ["tee-svg", "tee x.svg >/dev/null <<'EOF'", "xml"],
    ["cat-stdin-operands", "cat - - >note.md <<'EOF'", "markdown"],
    ["cat-dynamic-operand", "cat \"$INPUT\" >note.md <<'EOF'", "text"],
    ["tee-long-append", "tee --append note.md >/dev/null <<'EOF'", "markdown"],
    ["tee-end-options", "tee -- -note.md >/dev/null <<'EOF'", "markdown"],
    ["tee-unknown-option", "tee --unknown note.md >out.py <<'EOF'", "text"],
    ["tee-heredoc-on-stderr", "tee note.md <in >/dev/null 2<<'EOF'", "text"],
  ])("routes %s using its sinks", async (_label, header, language) => {
    const tree = await buildLoadedShellSourceTree(header + body);
    const embed = findFirstEmbed(tree.segments);
    expect(embed?.content.language).toBe(language);
    expect(embed?.presentation?.kind).toBe(
      language === "text" || language === "bash" ? undefined : "rich",
    );
  });

  it("renders a wrapper heredoc as text when tee writes to Markdown and Rust", async () => {
    const tree = await buildLoadedShellSourceTree(
      `bash -lc 'tee a.md <<EOF${body}' >b.rs`,
    );
    const wrapper = findFirstEmbed(tree.segments);
    assert(wrapper);
    const heredoc = findFirstEmbed(wrapper.content.segments);
    expect(heredoc?.content.language).toBe("text");
  });

  it("routes a wrapper child's stdout to the wrapper's redirected stderr", async () => {
    const tree = await buildLoadedShellSourceTree(
      `bash -lc 'cat 1>&2 <<EOF${body}' >out.rs 2>err.md`,
    );
    const wrapper = findFirstEmbed(tree.segments);
    assert(wrapper);
    const heredoc = findFirstEmbed(wrapper.content.segments);
    expect(heredoc?.content.language).toBe("markdown");
  });

  it("keeps tee's file sink and marks inherited stdout unknown after exec", async () => {
    const flow = await analyzeEmbedded(
      toolProgram("bash"),
      "exec >b.rs; tee a.md <<'EOF'" + body,
    );
    expect(flow?.sources).toMatchObject([
      {
        sinks: [
          { kind: "file", path: "a.md", mode: "overwrite" },
          { kind: "unknown" },
        ],
      },
    ]);
  });

  it("keeps Markdown when tee has an additional numeric file sink", async () => {
    const parsed = await loadParsedShellDocument(
      "tee out.md 2147483648>/dev/null <<'EOF'" + body,
    );
    if (!parsed.ok) throw new Error(parsed.reason);
    const { sources } = analyzeShellDocument(parsed.document, toolOutput);
    expect(sources).toMatchObject([
      {
        sinks: [
          { kind: "file", path: "out.md", mode: "overwrite" },
          { kind: "file", path: "2147483648", mode: "overwrite" },
          { kind: "discard" },
        ],
      },
    ]);
    const tree = buildValidatedTree(parsed.document);
    expect(findFirstEmbed(tree.segments)).toMatchObject({
      content: { language: "markdown" },
      presentation: { kind: "rich" },
    });
  });

  it("keeps Python program input when stdout is redirected to JSON", async () => {
    const tree = await buildLoadedShellSourceTree(
      "python3 - <<PY > out.json\nprint(1)\nPY",
    );
    expect(findFirstEmbed(tree.segments)).toMatchObject({
      content: { language: "python", text: "print(1)" },
      presentation: { kind: "rich" },
    });
  });

  it.each([
    ["cat-late-file-operand", "cat >note.md <<'EOF' a", "text", undefined],
    ["tee-late-operand", "tee >/dev/null <<'EOF' note.md", "markdown", "rich"],
  ])(
    "uses the late heredoc operand in %s",
    async (_label, header, language, presentation) => {
      const source = header + body;
      const tree = await buildLoadedShellSourceTree(source);
      const embed = findFirstEmbed(tree.segments);
      assert(embed);
      expect(embed.content.language).toBe(language);
      expect(embed.presentation?.kind).toBe(presentation);
      expect(reconstructSource(tree)).toBe(source);
    },
  );

  it.each([
    ["cat-fd0-replaced", "cat >note.md <<'EOF' 0>out"],
    ["cat-dup-stdin", "cat 3<<'EOF' 0<&3 >note.md"],
  ])("keeps the parser rejection for %s", async (_label, header) => {
    expect(await loadParsedShellDocument(header + body)).toMatchObject({
      ok: false,
      reason: "unsafe_shell_syntax",
      issue: "error_node",
    });
  });

  const markdownBody =
    "\n# Title\n\nSome *markdown* with a list:\n- a\n- b\nEOF";

  it.each([
    ["trigger", " && ", "tee 21420/doc.md >/dev/null", body],
    ["tee-and", " && ", "tee 21420/doc.md >/dev/null", markdownBody],
    ["tee-newline", "\n", "tee 21420/doc.md >/dev/null", markdownBody],
    ["cat-and", " && ", "cat >21420/doc.md", markdownBody],
    ["cat-newline", "\n", "cat >21420/doc.md", markdownBody],
  ])(
    "routes the nested [0, 0] heredoc in %s",
    async (_label, joiner, writer, heredoc) => {
      const command = `/run/current-system/sw/bin/zsh -lc "mkdir -p 21420${joiner}${writer} <<'EOF'${heredoc}"`;
      const tree = await buildLoadedShellSourceTree(command);
      const wrapper = findFirstEmbed(tree.segments);
      expect(wrapper?.content.language).toBe("bash");
      expect(findFirstEmbed(wrapper!.content.segments)).toMatchObject({
        content: {
          language: "markdown",
          text: heredoc.slice(1, -"\nEOF".length),
        },
        presentation: { kind: "rich" },
      });
    },
  );
});

it("retains a known tee operand and follows its outgoing pipe", async () => {
  const source = "tee f.md <<'EOF' | cat\n# Heading\nEOF";
  const flow = await analyzeEmbedded(toolProgram("bash"), source);
  expect(flow?.sources[0]?.sinks).toEqual([
    { kind: "file", path: "f.md", mode: "overwrite" },
    { kind: "tool-output" },
  ]);
  expect(
    buildFlowSourceTree(flow!).segments.find(({ kind }) => kind === "embed"),
  ).toMatchObject({
    content: { language: "markdown" },
  });
});

it("keeps a normalized header pipeline local to its wrapper payload", async () => {
  const inner = "cat <<EOF | python3\nprint(1)\nEOF";
  const flow = await analyzeEmbedded(
    toolProgram("bash"),
    `bash -lc '${inner}'`,
  );
  const child = flow?.sources[0]?.child;
  expect(child?.text).toBe(inner);
  const body = child?.sources[0];
  expect(body?.span).toEqual({
    start: inner.indexOf("print"),
    end: inner.indexOf("\nEOF"),
  });
  expect(body?.value.text).toBe("print(1)");
});

describe("literal output routing", () => {
  const file = (path: string) => ({ kind: "file", path });
  const echo = "echo-arguments";

  it.each([
    {
      command: "echo '# T' > a.md",
      language: "markdown",
      construct: echo,
      values: [["# T", "# T"]],
      sinks: [file("a.md")],
    },
    {
      command: "echo a b > a.md",
      language: "markdown",
      construct: echo,
      values: [["a b", "a b"]],
      sinks: [file("a.md")],
    },
    {
      command: "echo a  b > a.md",
      language: "markdown",
      construct: echo,
      values: [["a b", "a  b"]],
      sinks: [file("a.md")],
    },
    {
      command: String.raw`printf '[s]\nk=v\n' > x.ini`,
      language: "ini",
      construct: "printf-format",
      values: [["[s]\nk=v\n", String.raw`[s]\nk=v\n`]],
      sinks: [file("x.ini")],
    },
    {
      command: String.raw`printf '%s\n' '# a' > a.md`,
      language: "markdown",
      construct: "printf-argument",
      values: [["# a", "# a"]],
      sinks: [file("a.md")],
    },
    {
      command: String.raw`printf '%s\n' '# a' '# b' > a.md`,
      language: "markdown",
      construct: "printf-argument",
      values: [
        ["# a", "# a"],
        ["# b", "# b"],
      ],
      sinks: [file("a.md")],
    },
    {
      command: "echo x | tee a.md b.md >/dev/null",
      language: "markdown",
      construct: echo,
      values: [["x", "x"]],
      sinks: [file("a.md"), file("b.md"), { kind: "discard" }],
    },
    {
      command: "echo x | tee a.md b.py",
      language: "text",
      construct: echo,
      values: [["x", "x"]],
      sinks: [file("a.md"), file("b.py"), { kind: "tool-output" }],
    },
    {
      command: "echo x",
      language: "text",
      construct: echo,
      values: [["x", "x"]],
      sinks: [{ kind: "tool-output" }],
    },
    {
      command: "echo x >/dev/null",
      language: "text",
      construct: echo,
      values: [["x", "x"]],
      sinks: [{ kind: "discard" }],
    },
    {
      command: "echo '# T' > a.md >/dev/null",
      language: "text",
      construct: echo,
      values: [["# T", "# T"]],
      sinks: [{ kind: "unknown" }],
    },
    {
      command: "echo x | grep x",
      language: "text",
      construct: echo,
      values: [["x", "x"]],
      sinks: [{ kind: "unknown" }],
    },
  ] as const)(
    "projects $command as $language",
    async ({ command, language, construct, values, sinks }) => {
      const parsed = await loadParsedShellDocument(command);
      assert(parsed.ok);
      const flow = shellFlowDocument(parsed.document, toolOutput);
      expect(flow.sources.map(({ value }) => value.text)).toEqual(
        values.map(([decoded]) => decoded),
      );
      for (const [index, source] of flow.sources.entries()) {
        const [decoded, raw] = values[index]!;
        const start = command.indexOf(raw);
        const span = { start, end: start + raw.length };
        expect(source).toMatchObject({
          span,
          layout: "inline",
          origin: { language: "bash", construct },
          child: null,
        });
        expect(source.sinks).toHaveLength(sinks.length);
        const destinations = source.sinks.map((sink) =>
          sink.kind === "file" ? file(sink.path) : { kind: sink.kind },
        );
        for (const sink of sinks) expect(destinations).toContainEqual(sink);
        expect(resolveFlowLanguage(source.sinks).language).toBe(language);
        const prepare = prepareEmbedProjection({
          kind: "embed",
          span: source.span,
          content: { language, text: source.value.text, segments: [] },
          projection: source.value.projection,
        });
        assert(prepare);
        const project = prepare();
        expect(project(0)).toBe(span.start);
        expect(project(decoded.length)).toBe(span.end);
        expect(
          Array.from(decoded, (_, offset) =>
            command.slice(project(offset)!, project(offset + 1)!),
          ),
        ).toEqual(raw.match(/\\n| +|./g));
      }
      const tree = buildFlowSourceTree(flow);
      const embeds = tree.segments.filter(
        (segment) => segment.kind === "embed",
      );
      expect(
        embeds.map(({ content, presentation }) => ({
          language: content.language,
          text: content.text,
          presentation,
        })),
      ).toEqual(
        language === "text"
          ? []
          : values.map(([text]) => ({
              language,
              text,
              presentation: undefined,
            })),
      );
      for (const embed of embeds)
        expect(prepareEmbedProjection(embed)).not.toBeNull();
      expect(
        buildSourceRenderPieces(tree)
          .map((piece) =>
            piece.kind === "rich" ? piece.sourceText : piece.text,
          )
          .join(""),
      ).toBe(command);
    },
  );

  it.each(["echo a > f.md b", "echo -e '# T' > a.md"])(
    "does not create a source for %s",
    async (command) => {
      const parsed = await loadParsedShellDocument(command);
      assert(parsed.ok);
      const flow = shellFlowDocument(parsed.document, toolOutput);
      expect(flow.sources).toEqual([]);
      expect(
        buildSourceRenderPieces(buildFlowSourceTree(flow))
          .map((piece) => piece.text)
          .join(""),
      ).toBe(command);
    },
  );
});

it("keeps tee stdout ambiguous when multiple redirects end in discard", async () => {
  const command = "tee a.md > b.py >/dev/null <<'EOF'\nx\nEOF";
  const parsed = await loadParsedShellDocument(command);
  assert(parsed.ok);
  const flow = shellFlowDocument(parsed.document, toolOutput);
  expect(flow.sources[0]?.sinks).toEqual([
    { kind: "file", path: "a.md", mode: "overwrite" },
    { kind: "unknown" },
  ]);
  expect(await parseShellSemantic(command)).toMatchObject({ ok: false });
});

it.each(["/dev/stdout", "/dev/fd/1", "/dev/stderr"])(
  "keeps a tee copy to %s ambiguous after restoring multiply redirected stdout",
  async (target) => {
    const command = `tee ${target} 3>&1 2>&1 > b.py >/dev/null 1>&3 <<'EOF' | python3\nprint(1)\nEOF`;
    const parsed = await loadParsedShellDocument(command);
    assert(parsed.ok);
    const flow = shellFlowDocument(parsed.document, toolOutput);
    expect(flow.sources[0]?.sinks).toEqual([
      { kind: "unknown" },
      { kind: "unknown" },
    ]);
  },
);

describe("heredoc pipe routing", () => {
  it.each([
    ["| python3", "python", true],
    ["| python3 -", "python", true],
    ["| tee f.md", "markdown", false],
    ["| cat > f.md", "markdown", false],
    ["| cat | cat > f.md", "markdown", false],
    ["| tee f.md | cat > g.md", "markdown", false],
    ["| python3 script.py", "text", false],
    ["| a | b", "text", false],
    ["| cat <input >f.md", "text", false],
    ["| cat 1<&0 </dev/stdout >x.md", "markdown", false],
    ["| cat <&1 | python3", "text", false],
    ["| cat >f.md | python3", "text", false],
    ["| (cat >f.md)", "text", false],
    ["|& python3", "text", false],
  ] as const)("routes %s to %s", async (pipeline, language, isProgram) => {
    const command = `cat <<'EOF' ${pipeline}\nprint(1)\nEOF`;
    const flow = await analyzeEmbedded(toolProgram("bash"), command);
    if (flow === null) throw new Error("expected shell flow");
    const tree = buildFlowSourceTree(flow);
    expect(findFirstEmbed([...tree.segments])).toMatchObject({
      content: { language, text: "print(1)" },
    });
    expect(hasProgramStdinBlock(flow)).toBe(isProgram);
    expect(
      buildSourceRenderPieces(tree)
        .map((piece) => (piece.kind === "rich" ? piece.sourceText : piece.text))
        .join(""),
    ).toBe(command);
  });

  it.each(["cd d && ", "bash wrapper"])(
    "routes a pipe under %s",
    async (context) => {
      const command = "cat <<EOF | python3\nprint(1)\nEOF";
      const root =
        context === "bash wrapper"
          ? `bash -lc '${command}'`
          : context + command;
      const flow = await analyzeEmbedded(toolProgram("bash"), root);
      const shell = context === "bash wrapper" ? flow?.sources[0]?.child : flow;
      expect(shell?.sources[0]?.child?.language).toBe("python");
      expect(hasProgramStdinBlock(flow!)).toBe(true);
    },
  );

  it("passes the pipeline Bash stage's redirected output to its child analysis", async () => {
    const command =
      "cat <<'EOF' | bash >outer.md\ncat <<'INNER'\n# Nested\nINNER\nEOF";
    const flow = await analyzeEmbedded(toolProgram("bash"), command);
    const source = flow?.sources[0];
    const file = { kind: "file", path: "outer.md", mode: "overwrite" };
    expect(source?.sinks).toEqual([
      {
        kind: "program",
        language: "bash",
        channel: "stdin",
        output: { ...toolOutput, stdout: file },
      },
    ]);
    expect(source?.child?.sources[0]?.sinks).toEqual([file]);
    expect(hasProgramStdinBlock(flow!)).toBe(true);
  });
});

it("shares one suppression scan across independent heredoc pipelines", async () => {
  const count = 200;
  const parsed = await loadParsedShellDocument(
    "cat <<'EOF' | python3\npass\nEOF\n".repeat(count),
  );
  assert(parsed.ok);
  const first = parsed.document.program.children[0];
  const fold = vi.spyOn(shellParser, "foldParsedShellUnit");
  try {
    const flow = shellFlowDocument(parsed.document, toolOutput);
    expect(flow.sources).toHaveLength(count);
    expect(
      flow.sources.every(({ sinks }) =>
        sinks.some(
          (sink) => sink.kind === "program" && sink.language === "python",
        ),
      ),
    ).toBe(true);
    // Suppression folds each statement once for operators and once for commands.
    expect(fold.mock.calls.filter(([unit]) => unit === first)).toHaveLength(2);
    expect(
      fold.mock.calls.filter(([unit]) => unit === parsed.document.program),
    ).toHaveLength(1);
  } finally {
    fold.mockRestore();
  }
});
