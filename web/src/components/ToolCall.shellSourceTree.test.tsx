// @vitest-environment jsdom
import { render } from "preact";
import { act } from "preact/test-utils";
import { beforeAll, expect, it, vi } from "vitest";
import * as treeSitter from "web-tree-sitter";
import {
  HighlightGateContext,
  renderHighlightedSource,
  tokenize,
} from "../highlight";
import { buildFlowSourceTree } from "../lib/contentFlow";
import {
  toolProgram,
  analyzeEmbedded,
  getCachedEmbeddedAnalysis,
} from "../lib/embeddedFlow";
import * as embeddedFlow from "../lib/embeddedFlow";
import * as parser from "../lib/shellParser";
import { shellTailRepair } from "../lib/shellTailRepair";
import * as semanticApi from "../lib/shellSemantic";
import type { SourceNode } from "../lib/sourceTree";
import { buildSourceRenderPieces } from "../lib/sourceTreeRenderPlan";
import { warmHighlighting } from "../test-support/highlightWarmup";
import {
  actStep,
  joinedRows,
  stepAfterReady,
  type PollStage,
} from "../test-support/preactAct";
import { useSourceTree } from "../useSourceTree";
import styles from "../styles.css?raw";
import { ThemeContext } from "../useTheme";
import { SourceNodeView } from "./SourceNodeView";
import { Markdown } from "./Markdown";
import { ToolCall } from "./ToolCall";
import {
  changedColors,
  coloredPre,
  configureInstalledBytesParser,
  directPreColors,
  expectHighlightedPre,
  processLike,
  pythonMarkdown,
  pythonNoteHeredoc,
  pythonNoteScript,
  pythonPrefix,
  pythonSuffix,
  toolInput,
} from "./ToolCall.shellSourceTree.fixture";

beforeAll(configureInstalledBytesParser);
warmHighlighting(
  "bash",
  "python",
  "markdown",
  "xml",
  "javascript",
  "typescript",
  "json",
  "text",
);
const run = joinedRows();

function highlightedSourceTree(root: HTMLElement): PollStage {
  return stepAfterReady({
    description: "highlighted source tree",
    ready: () =>
      root.querySelector(
        `${treeSelector} pre.source-tree-block span[style*="color"]`,
      ) !== null,
  });
}

function characterColors(node: Node, color = ""): string[] {
  if (node instanceof HTMLElement) color = node.style.color || color;
  if (node instanceof Text) return Array.from(node.data, () => color);
  return Array.from(node.childNodes).flatMap((child) =>
    characterColors(child, color),
  );
}

const pythonBody = 'print("a")';
const pythonHeredoc = `python3 - <<'PY'\n${pythonBody}\nPY`;
const treeSelector = '[data-testid="source-tree-input"]';

async function expectCopiedCommand(
  root: HTMLElement,
  command: string,
  container = treeSelector,
) {
  const writeText = vi
    .fn<(text: string) => Promise<void>>()
    .mockResolvedValue(undefined);
  const clipboard = Object.getOwnPropertyDescriptor(navigator, "clipboard");
  Object.defineProperty(navigator, "clipboard", {
    configurable: true,
    value: { writeText },
  });
  try {
    await actStep(() => {
      root
        .querySelector<HTMLButtonElement>(
          `${container} > button[title="Copy to clipboard"]`,
        )!
        .click();
    });
    expect(writeText.mock.calls).toEqual([[command]]);
  } finally {
    if (clipboard) Object.defineProperty(navigator, "clipboard", clipboard);
    else Reflect.deleteProperty(navigator, "clipboard");
  }
}

it.for(
  [
    { writer: "cat > f.py", bodySelector: ".source-tree-rich-block pre" },
    {
      writer: "python3 -",
      bodySelector: "pre.source-tree-block:nth-of-type(2)",
    },
  ].flatMap(({ writer, bodySelector }) =>
    [
      { newline: "\n", lineEnding: "LF" },
      { newline: "\r\n", lineEnding: "CRLF" },
    ].flatMap(({ newline, lineEnding }) =>
      [0, 1, 2].map((blankLines) => ({
        writer,
        bodySelector,
        newline,
        lineEnding,
        blankLines,
      })),
    ),
  ),
)(
  "renders $writer with $blankLines trailing blank rows and copies it verbatim ($lineEnding)",
  ({ writer, bodySelector, newline, blankLines }, context) =>
    run(context, async ({ root, poll }) => {
      const header = `${writer} <<'EOF'${newline}`;
      const body = pythonBody + newline.repeat(blankLines);
      const command = `${header}${body}${newline}EOF`;
      await actStep(() => {
        render(toolInput(command, "dark"), root);
      });
      const bodyPre = () =>
        root.querySelector(`${treeSelector} > ${bodySelector}`);
      await poll(coloredPre(root, `${treeSelector} > ${bodySelector}`));
      const blocks = root.querySelectorAll(
        `${treeSelector} > .source-tree-block`,
      );
      expect(blocks).toHaveLength(3);
      expect(blocks[0]!.textContent).toBe(header);
      expect(blocks[2]!.tagName).toBe("PRE");
      // The body pre ends with the authored line terminator. Its final
      // newline terminates a row rather than creating an extra row.
      expect(bodyPre()!.textContent).toBe(body + newline);
      expect(blocks[2]!.textContent).toBe("EOF");
      await expectCopiedCommand(root, command);
    }),
);

it.for([
  {
    name: "Bash input",
    copyText: pythonHeredoc,
    bodyText: pythonBody + "\n",
    codeMode: false,
  },
  {
    name: "a double-quoted code-mode command",
    copyText: `await tools.exec_command({cmd: ${JSON.stringify(pythonHeredoc)}});`,
    bodyText: pythonBody + String.raw`\n`,
    codeMode: true,
  },
  {
    name: "a CRLF code-mode template command",
    copyText: `await tools.exec_command({cmd: \`${pythonHeredoc.replaceAll("\n", "\r\n")}\`});`,
    bodyText: pythonBody + "\r\n",
    codeMode: true,
  },
])(
  "renders one decoded, highlighted Python heredoc body in $name",
  ({ copyText, bodyText, codeMode }, context) =>
    run(context, async ({ root, poll }) => {
      const tokens = await tokenize(pythonBody, "python", "github-dark");
      expect(tokens).not.toBeNull();
      await actStep(() => {
        render(
          <>
            {codeMode ? (
              <ThemeContext.Provider value="dark">
                <ToolCall
                  name="exec"
                  driver="codex"
                  toolUseId="tool-code-mode-python-heredoc"
                  input={{ input: copyText }}
                />
              </ThemeContext.Provider>
            ) : (
              toolInput(copyText, "dark")
            )}
            <pre data-testid="python-reference">
              {renderHighlightedSource(pythonBody, tokens)}
            </pre>
          </>,
          root,
        );
      });
      const bodyBlocks = () =>
        Array.from(
          root.querySelectorAll(`${treeSelector} > pre.source-tree-block`),
        ).filter((block) => block.textContent.startsWith(pythonBody));
      await poll({
        description: "highlighted Python heredoc body",
        ready: () =>
          bodyBlocks().some((block) => characterColors(block).some(Boolean)),
      });
      const blocks = bodyBlocks();
      expect(blocks).toHaveLength(1);
      const body = blocks[0]!;
      expect(body.textContent).toBe(bodyText);
      expect(body.nextElementSibling?.textContent).toMatch(/^PY/);
      expect(
        body.querySelector('[data-testid="source-projected-inline"]'),
      ).toBeNull();
      expect(characterColors(body).slice(0, pythonBody.length)).toEqual(
        characterColors(
          root.querySelector('[data-testid="python-reference"]')!,
        ),
      );
      await expectCopiedCommand(root, copyText);
    }),
);

it("renders a Python note in place and copies the original Bash command", (context) =>
  run(context, async ({ root, poll }) => {
    const command = pythonNoteHeredoc(pythonNoteScript);
    const [pythonTokens, markdownTokens] = await Promise.all([
      tokenize(pythonNoteScript, "python", "github-dark"),
      tokenize(pythonMarkdown, "markdown", "github-dark"),
    ]);
    expect(pythonTokens).not.toBeNull();
    expect(markdownTokens).not.toBeNull();

    await actStep(() => {
      render(
        <>
          {toolInput(command, "dark")}
          <pre id="note-python-reference">
            {renderHighlightedSource(pythonNoteScript, pythonTokens)}
          </pre>
          <pre id="note-markdown-reference">
            {renderHighlightedSource(pythonMarkdown, markdownTokens)}
          </pre>
        </>,
        root,
      );
    });

    const rich = `${treeSelector} > .source-tree-rich-block`;
    await poll({
      description: "the Python heredoc source tree",
      ready: () => !!root.querySelector(treeSelector),
    });
    const blocks = Array.from(
      root.querySelectorAll(`${treeSelector} > .source-tree-block`),
    );
    expect(blocks.map((block) => block.tagName)).toEqual([
      "PRE",
      "PRE",
      "DIV",
      "PRE",
      "PRE",
    ]);
    const [header, before, note, after, terminator] = blocks;
    expect(header!.textContent).toBe("python3 - <<'EOF'\n");
    expect(before!.textContent).toBe(pythonPrefix);
    expect(after!.textContent).toBe(pythonSuffix + "\n");
    expect(terminator!.textContent).toBe("EOF");
    expect(note!.matches(".source-tree-rich-block")).toBe(true);
    expect(note!.querySelector(".text-content h2")?.textContent).toBe(
      "Section",
    );
    expect(
      Array.from(
        note!.querySelectorAll(".text-content li"),
        (li) => li.textContent,
      ),
    ).toEqual(["List item 1"]);

    const markdownSpans = root.querySelectorAll(
      `${treeSelector} span[data-testid="source-projected-inline"][data-language="markdown"]`,
    );
    expect(markdownSpans).toHaveLength(1);
    expect(after!.contains(markdownSpans[0]!)).toBe(true);
    expect(markdownSpans[0]!.textContent).toBe("\\n");

    await poll(
      coloredPre(
        root,
        `${treeSelector} > pre.source-tree-block:nth-of-type(2)`,
      ),
      coloredPre(
        root,
        `${treeSelector} > pre.source-tree-block:nth-of-type(3)`,
      ),
    );
    expect(
      new Set(characterColors(before!).filter(Boolean)).size,
    ).toBeGreaterThan(1);
    expect(
      new Set(characterColors(after!).filter(Boolean)).size,
    ).toBeGreaterThan(1);

    const search = '"## Section"';
    const searchStart = pythonSuffix.indexOf(search);
    const referenceStart = pythonNoteScript.indexOf(search);
    expect(
      characterColors(after!).slice(searchStart, searchStart + search.length),
    ).toEqual(
      characterColors(root.querySelector("#note-python-reference")!).slice(
        referenceStart,
        referenceStart + search.length,
      ),
    );

    await actStep(() => {
      note!
        .querySelector<HTMLButtonElement>('button[title="Show source"]')!
        .click();
    });
    const source = `${rich} pre`;
    await poll(coloredPre(root, source));
    const raw = root.querySelector(source)!;
    expect(raw.textContent).toBe(pythonMarkdown);
    expect(characterColors(raw)).toEqual(
      characterColors(root.querySelector("#note-markdown-reference")!),
    );
    expect(before!.textContent + raw.textContent + after!.textContent).toBe(
      pythonNoteScript + "\n",
    );

    await expectCopiedCommand(root, command);
  }));

it("renders decoded Markdown escapes and shows their raw Python spelling", (context) =>
  run(context, async ({ root, poll }) => {
    const raw = '# T\n\n- a\\tb \\"q\\"\n';
    const script = `note = """\n${raw}"""\nopen("note.md", "w").write(note)`;
    const rich = `${treeSelector} > .source-tree-rich-block`;
    await actStep(() => {
      render(toolInput(pythonNoteHeredoc(script), "dark"), root);
    });
    await poll(
      stepAfterReady({
        description: "the Python heredoc source tree",
        ready: () => root.querySelector(`${rich} .text-content li`) !== null,
      }),
    );
    expect(root.querySelector(`${rich} .text-content li`)?.textContent).toBe(
      'a b "q"',
    );
    const document = (await analyzeEmbedded(
      toolProgram("bash"),
      pythonNoteHeredoc(script),
    ))!;
    const richPieces = buildSourceRenderPieces(
      buildFlowSourceTree(document),
    ).flatMap((piece) =>
      piece.kind === "rich" && piece.mode === "rich-code" ? piece.pieces : [],
    );
    expect(
      richPieces.find(
        (piece) => piece.kind === "rich" && piece.mode === "rich-markdown",
      )?.text,
    ).toBe('# T\n\n- a\tb "q"\n');

    await actStep(() => {
      root
        .querySelector<HTMLButtonElement>(
          `${rich} button[title="Show source"]`,
        )!
        .click();
    });
    expect(root.querySelector(`${rich} pre`)?.textContent).toBe(raw);
  }));

it("suppresses a Markdown source that Python also prints to redirected stdout", (context) =>
  run(context, async ({ root, poll }) => {
    const script = [
      's = """',
      "## Redirected",
      '"""',
      'open("a.md", "w").write(s)',
      'open("control.md", "w").write("""',
      "## Control",
      '""")',
      "print(s)",
    ].join("\n");
    const command = `python3 - > b.py <<'EOF'\n${script}\nEOF`;
    await actStep(() => {
      render(toolInput(command, "dark"), root);
    });
    await poll(
      stepAfterReady({
        description: "the rendered Markdown control",
        ready: () =>
          root.querySelector(`${treeSelector} h2`)?.textContent === "Control",
      }),
    );
    expect(
      Array.from(
        root.querySelectorAll(`${treeSelector} h2`),
        (heading) => heading.textContent,
      ),
    ).toEqual(["Control"]);
  }));

it("keeps a note written to an untyped file in Python colors", (context) =>
  run(context, async ({ root, poll }) => {
    const script = pythonNoteScript.replace("plan.md", "notes.txt");
    const tokens = await tokenize(script, "python", "github-dark");
    expect(tokens).not.toBeNull();
    await actStep(() => {
      render(
        <>
          {toolInput(pythonNoteHeredoc(script), "dark")}
          <pre id="untyped-python-reference">
            {renderHighlightedSource(script, tokens)}
          </pre>
        </>,
        root,
      );
    });
    const body = `${treeSelector} > pre.source-tree-block:nth-of-type(2)`;
    await poll(coloredPre(root, body));
    expect(
      root.querySelector(`${treeSelector} .source-tree-rich-block`),
    ).toBeNull();
    expect(
      root.querySelector(
        `${treeSelector} [data-testid="source-projected-inline"]`,
      ),
    ).toBeNull();
    const block = root.querySelector(body)!;
    expect(block.textContent).toBe(script + "\n");
    expect(characterColors(block).slice(0, script.length)).toEqual(
      characterColors(root.querySelector("#untyped-python-reference")!),
    );
  }));

it("renders nested rich Markdown as a sibling between two code blocks", (context) =>
  run(context, async ({ root }) => {
    const markdown = "## Section\n\n- List item\n";
    const prefix = 'note = """\n';
    const suffix = '\n\n"""';
    const start = prefix.length;
    const end = start + markdown.length;
    const text = prefix + markdown + suffix;
    const tree: SourceNode = {
      language: "bash",
      text,
      segments: [
        {
          kind: "embed",
          span: { start: 0, end: text.length },
          presentation: { kind: "rich" },
          content: {
            language: "python",
            text,
            segments: [
              { kind: "text", span: { start: 0, end: start } },
              {
                kind: "embed",
                span: { start, end },
                presentation: { kind: "rich" },
                content: {
                  language: "markdown",
                  text: markdown,
                  segments: [
                    { kind: "text", span: { start: 0, end: markdown.length } },
                  ],
                },
              },
              { kind: "text", span: { start: end, end: text.length } },
            ],
          },
        },
      ],
    };

    await actStep(() => {
      render(<SourceNodeView root={tree} copyText={text} />, root);
    });
    const blocks = Array.from(
      root.querySelectorAll(`${treeSelector} > .source-tree-block`),
    );
    expect(blocks.map((block) => block.tagName)).toEqual(["PRE", "DIV", "PRE"]);
    const [before, rich, after] = blocks;
    expect(before!.classList.contains("source-tree-block-start")).toBe(true);
    expect(before!.textContent).toBe(prefix);
    expect(rich!.classList.contains("source-tree-rich-block")).toBe(true);
    expect(rich!.querySelector("h2")?.textContent).toBe("Section");
    expect(rich!.querySelector("li")?.textContent).toBe("List item");
    await actStep(() => {
      rich!
        .querySelector<HTMLButtonElement>('button[title="Show source"]')!
        .click();
    });
    expect(rich!.querySelector("pre")?.textContent).toBe(markdown + "\n");
    expect(after!.classList.contains("source-tree-block-end")).toBe(true);
    expect(after!.textContent).toBe(suffix.slice(1));
    expect(after!.firstChild?.textContent).toBe("\n");
  }));

it("renders inline Python without the semantic shell script selector", (context) =>
  run(context, async ({ root, poll }) => {
    await actStep(() => {
      render(toolInput("python3 -c 'print(42)'", "dark"), root);
    });
    await poll(
      {
        description: "inline Python source tree",
        ready: () => !!root.querySelector(treeSelector),
      },
      highlightedSourceTree(root),
    );
    expect(
      root.querySelector('[data-testid="semantic-shell-script"]'),
    ).toBeNull();
  }));

it.for([
  [`echo '{"a": 1}' > x.json`, "json", '{"a": 1}'],
  [String.raw`printf '# T\n' > notes.md`, "markdown", String.raw`# T\n`],
] as const)(
  "highlights literal output inline for %s",
  ([command, language, raw], context) =>
    run(context, async ({ root, poll }) => {
      await actStep(() => {
        render(toolInput(command, "dark"), root);
      });
      const selector = `${treeSelector} [data-testid="source-projected-inline"][data-language="${language}"]`;
      await poll({
        description: "source-tree input",
        ready: () => root.querySelector(treeSelector) !== null,
      });
      const spans = root.querySelectorAll(selector);
      expect(spans).toHaveLength(1);
      expect(spans[0]?.textContent).toBe(raw);
      await poll({
        description: `inline ${language} highlighting`,
        ready: () =>
          root.querySelector(`${selector} span[style*="color:"]`) !== null,
      });
      expect(
        root.querySelector(`${treeSelector} pre.source-tree-block`)
          ?.textContent,
      ).toBe(command);
      await expectCopiedCommand(root, command);
    }),
);

it("keeps recognized semantic and source-tree selectors through a theme rerender", (context) =>
  run(context, async ({ root, poll }) => {
    const command = "python3 - <<'PY'\nprint(1)\nPY";
    const parse = vi.spyOn(treeSitter.Parser.prototype, "parse");
    const unhandled: unknown[] = [];
    const listener = (reason: unknown): void => {
      unhandled.push(reason);
    };

    processLike.on("unhandledRejection", listener);
    try {
      void act(() => {
        render(toolInput(command, "dark"), root);
      });
      await poll(
        {
          description: "source-tree input selector",
          ready: () =>
            !!root.querySelector('[data-testid="source-tree-input"]'),
        },
        coloredPre(root, '[data-testid="source-tree-input"] pre.write-content'),
      );
      const darkColors = directPreColors(
        root,
        '[data-testid="source-tree-input"] pre.write-content',
      );
      expect(
        root.querySelector('[data-testid="semantic-shell-script"]'),
      ).not.toBeNull();
      expect(
        root.querySelector('[data-testid="source-tree-input"]'),
      ).not.toBeNull();
      expectHighlightedPre(
        root,
        '[data-testid="source-tree-input"] pre.write-content',
      );
      expect(parse.mock.calls.map(([text]) => text)).toEqual([
        command,
        "print(1)",
      ]);

      void act(() => {
        render(toolInput(command, "light"), root);
      });
      expect(
        root.querySelector('[data-testid="semantic-shell-script"]'),
      ).not.toBeNull();
      expect(
        root.querySelector('[data-testid="source-tree-input"]'),
      ).not.toBeNull();
      await poll(
        changedColors(
          root,
          '[data-testid="source-tree-input"] pre.write-content',
          darkColors,
        ),
      );
      const lightColors = directPreColors(
        root,
        '[data-testid="source-tree-input"] pre.write-content',
      );
      expect(lightColors).not.toEqual(darkColors);
      expect(
        root.querySelector('[data-testid="semantic-shell-script"]'),
      ).not.toBeNull();
      expect(
        root.querySelector('[data-testid="source-tree-input"]'),
      ).not.toBeNull();
      expect(parse.mock.calls.map(([text]) => text)).toEqual([
        command,
        "print(1)",
      ]);

      await actStep();
      expect(unhandled).toEqual([]);
    } finally {
      processLike.off("unhandledRejection", listener);
    }
  }));

it("keeps ambiguous variable redirect input raw and highlighted", (context) =>
  run(context, async ({ root, poll }) => {
    const command = "cat >{fd}>b";
    const load = vi.spyOn(parser, "loadParsedShellDocument");
    const unhandled: unknown[] = [];
    const listener = (reason: unknown): void => {
      unhandled.push(reason);
    };

    processLike.on("unhandledRejection", listener);
    try {
      void act(() => {
        render(toolInput(command, "dark"), root);
      });

      const firstLoad = load.mock.results[0]?.value as
        | Promise<unknown>
        | undefined;
      expect(firstLoad).toBeDefined();
      if (!firstLoad) return;

      await act(async () => {
        await firstLoad.catch(() => undefined);
      });
      await poll(coloredPre(root, "pre.write-content"));

      const raw = root.querySelector<HTMLPreElement>("pre.write-content");
      expect(raw).not.toBeNull();
      expect(raw?.textContent).toBe(command);
      expectHighlightedPre(root, "pre.write-content");
      expect(root.querySelector('[data-testid="source-tree-input"]')).toBe(
        null,
      );
      expect(root.querySelector('[data-testid^="semantic-shell-"]')).toBe(null);

      await actStep();
      expect(unhandled).toEqual([]);
    } finally {
      processLike.off("unhandledRejection", listener);
    }
  }));

it("keeps atomic-close suffix commands exact and highlighted", (context) =>
  run(context, async ({ root, poll }) => {
    const sources = [
      'cat >&-""',
      'cat <&-""',
      "cat >&- x",
      "cat <&- x",
      "bash -c 'echo x' >&- x",
    ] as const;
    const load = vi.spyOn(parser, "loadParsedShellDocument");
    const unhandled: unknown[] = [];
    const listener = (reason: unknown): void => {
      unhandled.push(reason);
    };

    processLike.on("unhandledRejection", listener);
    try {
      for (const source of sources) {
        void act(() => {
          render(toolInput(source, "dark"), root);
        });
        const result = load.mock.results.at(-1)?.value as
          | Promise<unknown>
          | undefined;
        expect(result, source).toBeDefined();
        if (!result) continue;
        await act(async () => {
          await result;
        });
        await poll(coloredPre(root, "pre.write-content"));
        const raw = root.querySelector<HTMLPreElement>("pre.write-content");
        expect(raw?.textContent, source).toBe(source);
        expectHighlightedPre(root, "pre.write-content");
        expect(
          root.querySelector('[data-testid^="semantic-shell-"]'),
          source,
        ).toBeNull();
        await act(() => {
          render(null, root);
        });
      }
      await actStep();
      expect(unhandled).toEqual([]);
    } finally {
      processLike.off("unhandledRejection", listener);
    }
  }));

it("keeps adjacent fd-zero commands raw and highlighted", (context) =>
  run(context, async ({ root, poll }) => {
    const sources = [
      "cat 0\\\n>out",
      "cat 0\\\r\n>out",
      "cat 01\\\n>out",
      "cat 01\\\r\n>out",
      "cat >a 0\\\n>/tmp/output.py <<EOF\nprint(1)\nEOF",
      "cat >a 0\\\r\n>/tmp/output.py <<EOF\r\nprint(1)\r\nEOF",
      "cat <<EOF 0\\\n>/tmp/output.py\nprint(1)\nEOF",
      "cat <<EOF 0\\\r\n>/tmp/output.py\r\nprint(1)\r\nEOF",
      "cat >a 0>/tmp/output.py <<EOF\nprint(1)\nEOF",
      "cat >a 0>&1",
      "cat >a 0<&1",
      "cat >a 01>/tmp/output.py",
      "cat >a 0>/tmp/output.py 1>&2",
      "bash -c 'cat >a 0>/tmp/output.py'",
    ] as const;
    const load = vi.spyOn(parser, "loadParsedShellDocument");
    const unhandled: unknown[] = [];
    const listener = (reason: unknown): void => {
      unhandled.push(reason);
    };

    processLike.on("unhandledRejection", listener);
    try {
      for (const source of sources) {
        void act(() => {
          render(toolInput(source, "dark"), root);
        });
        const result = load.mock.results.at(-1)?.value as
          | Promise<unknown>
          | undefined;
        expect(result, source).toBeDefined();
        if (!result) continue;
        await act(async () => {
          await result;
        });
        await poll(coloredPre(root, "pre.write-content"));
        expect(root.querySelector("pre.write-content")?.textContent).toBe(
          source,
        );
        expectHighlightedPre(root, "pre.write-content");
        expect(root.querySelector('[data-testid="source-tree-input"]')).toBe(
          null,
        );
        expect(root.querySelector('[data-testid^="semantic-shell-"]')).toBe(
          null,
        );
        await act(() => {
          render(null, root);
        });
      }
      await actStep();
      expect(unhandled).toEqual([]);
    } finally {
      processLike.off("unhandledRejection", listener);
    }
  }));

it("keeps spaced continuation arguments structured", (context) =>
  run(context, async ({ root, poll }) => {
    const sources = [
      "cat >a 0 \\\n>out",
      "cat >a 0 \\\r\n>out",
      "cat {fd} \\\n>out",
      "cat {fd} \\\r\n>out",
    ] as const;
    const load = vi.spyOn(parser, "loadParsedShellDocument");
    const unhandled: unknown[] = [];
    const listener = (reason: unknown): void => {
      unhandled.push(reason);
    };

    processLike.on("unhandledRejection", listener);
    try {
      for (const source of sources) {
        void act(() => {
          render(toolInput(source, "dark"), root);
        });
        const result = load.mock.results.at(-1)?.value as
          | Promise<unknown>
          | undefined;
        expect(result, source).toBeDefined();
        if (!result) continue;
        await act(async () => {
          await result;
        });
        await poll(
          stepAfterReady({
            description: "structured shell source",
            ready: () => root.querySelector(treeSelector) !== null,
          }),
          coloredPre(root, "pre.write-content"),
        );
        expectHighlightedPre(root, "pre.write-content");
        expect(root.querySelector('[data-testid^="semantic-shell-"]')).toBe(
          null,
        );
        await act(() => {
          render(null, root);
        });
      }
      await actStep();
      expect(unhandled).toEqual([]);
    } finally {
      processLike.off("unhandledRejection", listener);
    }
  }));

it("renders continued variable descriptors as typed raw fallbacks", (context) =>
  run(context, async ({ root, poll }) => {
    const sources = [
      "cat {fd}\\\n>out",
      "cat {fd}\\\r\n>out",
      "cat >a {fd}\\\n>/tmp/output.py <<EOF\nprint(1)\nEOF",
      "cat >a {fd}\\\r\n>/tmp/output.py <<EOF\r\nprint(1)\r\nEOF",
      "{fd}\\\n>out echo hi",
      "{fd}\\\r\n>out echo hi",
      "{fd}\\\n>out bash -c 'echo hi'",
      "{fd}\\\r\n>out bash -c 'echo hi'",
      "{a}\\\n>one {b}\\\n>two echo hi",
    ] as const;
    const load = vi.spyOn(parser, "loadParsedShellDocument");
    const unhandled: unknown[] = [];
    const listener = (reason: unknown): void => {
      unhandled.push(reason);
    };

    processLike.on("unhandledRejection", listener);
    try {
      for (const source of sources) {
        void act(() => {
          render(toolInput(source, "dark"), root);
        });
        const result = load.mock.results.at(-1)?.value as
          | Promise<{ ok: boolean; document?: { source: string } }>
          | undefined;
        expect(result, source).toBeDefined();
        expect(load.mock.calls.at(-1)?.[0], source).toBe(source);
        if (!result) continue;
        let loaded:
          | { ok: boolean; reason?: string; issue?: string }
          | undefined;
        await act(async () => {
          loaded = await result;
        });
        expect(loaded, source).toMatchObject({
          ok: false,
          reason: "unsafe_shell_syntax",
          issue: "error_node",
        });
        await poll(coloredPre(root, "pre.write-content"));
        const raw = root.querySelector<HTMLPreElement>("pre.write-content");
        expect(raw?.textContent, source).toBe(source);
        expectHighlightedPre(root, "pre.write-content");
        expect(
          root.querySelector('[data-testid="source-tree-input"]'),
          source,
        ).toBeNull();
        expect(
          root.querySelector('[data-testid^="semantic-shell-"]'),
          source,
        ).toBeNull();
        await act(() => {
          render(null, root);
        });
      }
      await actStep();
      expect(unhandled).toEqual([]);
    } finally {
      processLike.off("unhandledRejection", listener);
    }
  }));

it("renders recovered-prefix and merged-word inputs as typed raw fallbacks", (context) =>
  run(context, async ({ root, poll }) => {
    const sources = [
      "{fd}\\\n>one echo >two bash -c 'echo hi'",
      "{fd}\\\r\n>one echo >two bash -c 'echo hi'",
      "{fd}\\\n>&- echo hi",
      "{fd}\\\r\n>&- echo hi",
      "{fd}\\\n<&- echo hi",
      "{fd}\\\r\n<&- echo hi",
      "{a}\\\n>one {b} \\\n>two cat >/tmp/output.py <<EOF\nprint(1)\nEOF",
      "{a}\\\r\n>one {b} \\\r\n>two cat >/tmp/output.py <<EOF\r\nprint(1)\r\nEOF",
    ] as const;
    const load = vi.spyOn(parser, "loadParsedShellDocument");
    const unhandled: unknown[] = [];
    const listener = (reason: unknown): void => {
      unhandled.push(reason);
    };

    processLike.on("unhandledRejection", listener);
    try {
      for (const source of sources) {
        void act(() => {
          render(toolInput(source, "dark"), root);
        });
        const result = load.mock.results.at(-1)?.value as
          | Promise<{ ok: boolean }>
          | undefined;
        expect(result, source).toBeDefined();
        if (!result) continue;
        let loaded:
          | { ok: boolean; reason?: string; issue?: string }
          | undefined;
        await act(async () => {
          loaded = await result;
        });
        expect(loaded, source).toMatchObject({
          ok: false,
          reason: "unsafe_shell_syntax",
          issue: "error_node",
        });
        await poll(coloredPre(root, "pre.write-content"));
        const raw = root.querySelector<HTMLPreElement>("pre.write-content");
        expect(raw?.textContent, source).toBe(source);
        expectHighlightedPre(root, "pre.write-content");
        expect(
          root.querySelector('[data-testid="source-tree-input"]'),
          source,
        ).toBeNull();
        expect(
          root.querySelector('[data-testid^="semantic-shell-"]'),
          source,
        ).toBeNull();
        await act(() => {
          render(null, root);
        });
      }
      await actStep();
      expect(unhandled).toEqual([]);
    } finally {
      processLike.off("unhandledRejection", listener);
    }
  }));

it("keeps malformed recovered-prefix errors typed and raw in the real hook", (context) =>
  run(context, async ({ root, poll }) => {
    const sources = [
      "{fd}\\\n>one bash -c 'echo hi' )",
      "{fd}\\\r\n>one bash -c 'echo hi' )",
      "{fd}\\\n>one echo >two )",
      "{fd}\\\r\n>one echo >two )",
      "{fd}\\\n>one echo >two $(",
      "{fd}\\\r\n>one echo >two $(",
    ] as const;
    const unhandled: unknown[] = [];
    const listener = (reason: unknown): void => {
      unhandled.push(reason);
    };

    processLike.on("unhandledRejection", listener);
    try {
      for (const source of sources) {
        void act(() => {
          render(toolInput(source, "dark"), root);
        });

        let parsed!: Awaited<ReturnType<typeof parser.loadParsedShellDocument>>;
        let sourceTree!: Awaited<
          ReturnType<typeof parser.loadParsedShellDocument>
        >;
        let semantic!: Awaited<
          ReturnType<typeof semanticApi.parseShellSemantic>
        >;
        await act(async () => {
          [parsed, sourceTree, semantic] = await Promise.all([
            parser.loadParsedShellDocument(source),
            parser.loadParsedShellDocument(source),
            semanticApi.parseShellSemantic(source),
          ]);
        });

        expect(parsed, source).toMatchObject({
          ok: false,
          reason: "unsafe_shell_syntax",
          issue: "error_node",
        });
        expect(sourceTree, source).toMatchObject({
          ok: false,
          reason: "unsafe_shell_syntax",
        });
        expect(semantic, source).toMatchObject({
          ok: false,
          code: "unsafe_shell_syntax",
        });

        await poll(coloredPre(root, "pre.write-content"));
        const raw = root.querySelector<HTMLPreElement>("pre.write-content");
        expect(raw?.textContent, source).toBe(source);
        expectHighlightedPre(root, "pre.write-content");
        expect(
          root.querySelector('[data-testid="source-tree-input"]'),
          source,
        ).toBeNull();
        expect(
          root.querySelector('[data-testid="source-projected-inline"]'),
          source,
        ).toBeNull();
        expect(
          root.querySelector('[data-testid^="semantic-shell-"]'),
          source,
        ).toBeNull();
        expect(root.querySelector(".source-tree-rich-block"), source).toBe(
          null,
        );
        await act(() => {
          render(null, root);
        });
      }
      await actStep();
      expect(unhandled).toEqual([]);
    } finally {
      processLike.off("unhandledRejection", listener);
    }
  }));

it("keeps malformed atomic-close error fragments typed and raw in the real hook", (context) =>
  run(context, async ({ root, poll }) => {
    const descriptors = ["", "2", "{fd}"] as const;
    const operators = [">&-", "<&-"] as const;
    const fragments = ['""( extra', '"" ) extra', '""` extra'] as const;
    const sources = descriptors.flatMap((descriptor) =>
      operators.flatMap((operator) =>
        fragments.map((fragment) => `cat ${descriptor}${operator}${fragment}`),
      ),
    );
    sources.push(
      'cat >/tmp/output.py 2>&-""( extra <<EOF\nprint(1)\nEOF',
      'cat >/tmp/output.py 2>&-""( extra <<EOF\r\nprint(1)\r\nEOF',
    );
    const unhandled: unknown[] = [];
    const listener = (reason: unknown): void => {
      unhandled.push(reason);
    };

    processLike.on("unhandledRejection", listener);
    try {
      for (const source of sources) {
        void act(() => {
          render(toolInput(source, "dark"), root);
        });

        let parsed!: Awaited<ReturnType<typeof parser.loadParsedShellDocument>>;
        let sourceTree!: Awaited<
          ReturnType<typeof parser.loadParsedShellDocument>
        >;
        let semantic!: Awaited<
          ReturnType<typeof semanticApi.parseShellSemantic>
        >;
        await act(async () => {
          [parsed, sourceTree, semantic] = await Promise.all([
            parser.loadParsedShellDocument(source),
            parser.loadParsedShellDocument(source),
            semanticApi.parseShellSemantic(source),
          ]);
        });

        expect(parsed, source).toMatchObject({
          ok: false,
          reason: "unsafe_shell_syntax",
          issue: "error_node",
        });
        expect(sourceTree, source).toMatchObject({
          ok: false,
          reason: "unsafe_shell_syntax",
        });
        expect(semantic, source).toMatchObject({
          ok: false,
          code: "unsafe_shell_syntax",
        });

        await poll(coloredPre(root, "pre.write-content"));
        const raw = root.querySelector<HTMLPreElement>("pre.write-content");
        expect(raw?.textContent, source).toBe(source);
        expectHighlightedPre(root, "pre.write-content");
        expect(
          root.querySelector('[data-testid="source-tree-input"]'),
          source,
        ).toBeNull();
        expect(
          root.querySelector('[data-testid="source-projected-inline"]'),
          source,
        ).toBeNull();
        expect(
          root.querySelector('[data-testid^="semantic-shell-"]'),
          source,
        ).toBeNull();
        expect(root.querySelector(".source-tree-rich-block"), source).toBe(
          null,
        );
        await act(() => {
          render(null, root);
        });
      }
      await actStep();
      expect(unhandled).toEqual([]);
    } finally {
      processLike.off("unhandledRejection", listener);
    }
  }));

const orphanedRows = (["", "2", "{fd}"] as const).flatMap((descriptor) =>
  ([">&-", "<&-"] as const).map((operator) => ({
    descriptor,
    operator,
    redirect: descriptor + operator,
  })),
);

it.for(orphanedRows)(
  "keeps orphaned nonempty atomic-close continuations raw in the real hook ($redirect)",
  ({ descriptor, operator }, context) =>
    run(context, async ({ root, poll }) => {
      const lineEndings = ["\n", "\r\n"] as const;
      const fragments = ["x", '"x"', "$(printf x)"] as const;
      const malformedFragments = ['""(', '"" )', '""`'] as const;
      const sources: string[] = [];

      for (const lineEnding of lineEndings) {
        for (const fragment of fragments) {
          sources.push(
            `: ${descriptor}${operator}\\${lineEnding}${fragment}`,
            `bash -c 'echo hi' ${descriptor}${operator}\\${lineEnding}${fragment}`,
            `cat >/tmp/output.py ${descriptor}${operator}\\${lineEnding}${fragment} <<EOF${lineEnding}print(1)${lineEnding}EOF`,
          );
          for (const malformed of malformedFragments) {
            sources.push(
              `cat >/tmp/output.py ${descriptor}${operator}\\${lineEnding}${malformed} extra <<EOF${lineEnding}print(1)${lineEnding}EOF`,
            );
          }
        }
      }

      const unhandled: unknown[] = [];
      const listener = (reason: unknown): void => {
        unhandled.push(reason);
      };

      processLike.on("unhandledRejection", listener);
      try {
        for (const source of sources) {
          void act(() => {
            render(toolInput(source, "dark"), root);
          });

          let parsed!: Awaited<
            ReturnType<typeof parser.loadParsedShellDocument>
          >;
          let sourceTree!: Awaited<
            ReturnType<typeof parser.loadParsedShellDocument>
          >;
          let semantic!: Awaited<
            ReturnType<typeof semanticApi.parseShellSemantic>
          >;
          await act(async () => {
            [parsed, sourceTree, semantic] = await Promise.all([
              parser.loadParsedShellDocument(source),
              parser.loadParsedShellDocument(source),
              semanticApi.parseShellSemantic(source),
            ]);
          });

          expect(parsed, source).toMatchObject({
            ok: false,
            reason: "unsafe_shell_syntax",
            issue: "error_node",
          });
          expect(sourceTree, source).toMatchObject({
            ok: false,
            reason: "unsafe_shell_syntax",
          });
          expect(semantic, source).toMatchObject({
            ok: false,
            code: "unsafe_shell_syntax",
          });

          await poll(coloredPre(root, "pre.write-content"));
          const raw = root.querySelector<HTMLPreElement>("pre.write-content");
          expect(raw?.textContent, source).toBe(source);
          expectHighlightedPre(root, "pre.write-content");
          expect(
            root.querySelector('[data-testid="source-tree-input"]'),
            source,
          ).toBeNull();
          expect(
            root.querySelector('[data-testid="source-projected-inline"]'),
            source,
          ).toBeNull();
          expect(
            root.querySelector('[data-testid^="semantic-shell-"]'),
            source,
          ).toBeNull();
          expect(root.querySelector(".source-tree-rich-block"), source).toBe(
            null,
          );
          await act(() => {
            render(null, root);
          });
        }
        await actStep();
        expect(unhandled).toEqual([]);
      } finally {
        processLike.off("unhandledRejection", listener);
      }
    }),
);

const markdownBody = "# Title\n\nSome *markdown*\nwith a list:\n- a\n- b";
beforeAll(() => {
  const stylesheet = document.createElement("style");
  stylesheet.textContent = styles.replace(/^@import .*;$/gm, "");
  document.head.appendChild(stylesheet);
  return () => {
    stylesheet.remove();
  };
});

it("shows the exact source of both rich heredocs inside the semantic write", (context) =>
  run(context, async ({ root, poll }) => {
    const secondBody = "## Second\n\n  Exact *spacing*";
    const command = `cat > a.md <<'A'\n${markdownBody}\nA\ncat > b.md <<'B'\n${secondBody}\nB`;
    await actStep(() => {
      render(toolInput(command, "dark"), root);
    });
    const selector =
      '[data-testid="semantic-shell-write"] .source-tree-rich-block';
    const blocks = () => Array.from(root.querySelectorAll(selector));
    await poll(
      stepAfterReady({
        description: "both rendered heredoc headings inside the semantic write",
        ready: () =>
          blocks()
            .map((block) => block.querySelector("h1, h2")?.textContent)
            .join(",") === "Title,Second",
      }),
    );

    const richBlocks = blocks();
    await actStep(() => {
      for (const block of richBlocks) {
        const toggle = block.querySelector<HTMLButtonElement>(
          'button[title="Show source"]',
        );
        expect(toggle).not.toBeNull();
        toggle!.click();
      }
    });
    expect(
      blocks().map((block) => block.querySelector("pre")?.textContent),
    ).toEqual([markdownBody + "\n", secondBody + "\n"]);
  }));

it("preserves authored spaces in a prose Markdown source tree", (context) =>
  run(context, async ({ root }) => {
    await actStep(() => {
      render(
        <div class="source-tree-blocks">
          <Markdown text="left    right" />
        </div>,
        root,
      );
    });
    const markdown = root.querySelector(".markdown")!;
    expect(markdown.textContent).toBe("left    right");
    expect(markdown.classList.contains("markdown-document")).toBe(false);
    expect(getComputedStyle(markdown).whiteSpace).toBe("");
    expect(
      getComputedStyle(markdown.closest(".source-tree-blocks")!).whiteSpace,
    ).toBe("pre-wrap");
  }));

const markdownTee = "tee 21420/doc.md >/dev/null";
const markdownCat = "cat >21420/doc.md";

function wrappedHeredoc(joiner: string, writer: string, content: string) {
  return `/run/current-system/sw/bin/zsh -lc "mkdir -p 21420${joiner}${writer} <<'EOF'\n${content}\nEOF"`;
}

it.for([
  ["tee after &&", " && ", markdownTee],
  ["cat after &&", " && ", markdownCat],
  ["tee after a newline", "\n", markdownTee],
  ["cat after a newline", "\n", markdownCat],
] as const)(
  "renders wrapped Markdown heredoc and shows highlighted source for %s",
  ([, joiner, writer], context) =>
    run(context, async ({ root, poll }) => {
      void act(() => {
        render(
          toolInput(wrappedHeredoc(joiner, writer, markdownBody), "dark"),
          root,
        );
      });
      const preview = ".source-tree-rich-block .text-content";
      await poll({
        description: "rendered Markdown list",
        ready: () => root.querySelectorAll(`${preview} li`).length === 2,
      });
      expect(root.querySelector(`${preview} h1`)?.textContent).toBe("Title");
      expect(root.querySelector(`${preview} em`)?.textContent).toBe("markdown");
      expect(root.querySelectorAll(`${preview} li`)).toHaveLength(2);
      expect(root.querySelector(`${preview} p`)?.textContent).toBe(
        "Some markdown\nwith a list:",
      );
      expect(getComputedStyle(root.querySelector(preview)!).whiteSpace).toBe(
        "normal",
      );

      const toggle = root.querySelector<HTMLButtonElement>(
        '.source-tree-rich-block button[title="Show source"]',
      );
      expect(toggle).not.toBeNull();
      await actStep(() => {
        toggle!.click();
      });

      const source = ".source-tree-rich-block pre";
      await poll(coloredPre(root, source));
      expectHighlightedPre(root, source);
      expect(root.querySelector(source)?.textContent).toBe(markdownBody + "\n");
      expect(root.querySelector(preview)).toBeNull();
    }),
);

it.for([
  ["a variable", "$X"],
  ["a backtick substitution", "`printf inline`"],
] as const)(
  "renders plain shell source when the wrapper expands %s",
  ([, expansion], context) =>
    run(context, async ({ root, poll }) => {
      const command = wrappedHeredoc(
        " && ",
        markdownTee,
        `${markdownBody}\n${expansion}`,
      );
      await act(() => {
        render(toolInput(command, "dark"), root);
      });
      await poll(highlightedSourceTree(root));
      expect(root.querySelector(".source-tree-rich-block")).toBeNull();
      expect(
        root.querySelector(`${treeSelector} pre.source-tree-block`)
          ?.textContent,
      ).toBe(command);
    }),
);

it("keeps a rich sibling when a nested Bash payload fails to parse", (context) =>
  run(context, async ({ root, poll }) => {
    const command = `bash -c 'echo "unterminated'; cat > g.md <<'EOF'\n# Sibling\nEOF`;
    const heading = `${treeSelector} .source-tree-rich-block h1`;
    await act(() => {
      render(toolInput(command, "dark"), root);
    });
    await poll(
      stepAfterReady({
        description: "rendered sibling heading",
        ready: () => root.querySelector(heading) !== null,
      }),
    );
    expect(root.querySelector(heading)?.textContent).toBe("Sibling");
    expect(
      root.querySelector(
        `${treeSelector} [data-testid="source-projected-inline"][data-language="bash"]`,
      )?.textContent,
    ).toBe('echo "unterminated');
  }));

it.for(["cat >x.svg", "tee x.svg >/dev/null"])(
  "renders an SVG image preview for %s",
  (writer, context) =>
    run(context, async ({ root, poll }) => {
      const command = [
        `${writer} <<'EOF'`,
        '<svg xmlns="http://www.w3.org/2000/svg" width="32" height="32"><rect width="32" height="32"/></svg>',
        "EOF",
      ].join("\n");
      void act(() => {
        render(toolInput(command, "dark"), root);
      });
      const preview = '.source-tree-rich-block img[alt="SVG preview"]';
      await poll(
        stepAfterReady({
          description: "rendered SVG image preview",
          ready: () => root.querySelector(preview) !== null,
        }),
      );
    }),
);

it.for(["|| true", "|& cat"])(
  "renders an interpreter heredoc before %s as plain text",
  (header, context) =>
    run(context, async ({ root, poll }) => {
      const command = `python3 - <<PY ${header}\nprint(7)\nPY`;
      void act(() => {
        render(toolInput(command, "dark"), root);
      });
      const selector = '[data-testid="source-tree-input"]';
      await poll(highlightedSourceTree(root));
      const tree = root.querySelector(selector)!;
      expect(tree.querySelector("pre.source-tree-block")?.textContent).toBe(
        command,
      );
      expect(
        Array.from(
          tree.querySelectorAll('[data-testid="source-projected-inline"]'),
          (piece) => [piece.getAttribute("data-language"), piece.textContent],
        ),
      ).toEqual([["text", "print(7)"]]);
      expect(tree.querySelector(".source-tree-rich-block")).toBeNull();
      expect(
        root.querySelector('[data-testid="semantic-shell-script"]'),
      ).toBeNull();
    }),
);

it.for([
  [" && cat <<DOC || true", false],
  [" | cat <<DOC |& cat", false],
  ["; cat <<DOC || true", true],
  ["\ncat <<DOC |& cat", true],
] as const)(
  "renders the earlier wrapper before %j with ordinary operator scope",
  ([suffix, keepsWrapper], context) =>
    run(context, async ({ root, poll }) => {
      const command = `bash -c 'python3 - <<PY\nprint(7)\nPY'${suffix}\nouter\nDOC`;
      void act(() => {
        render(toolInput(command, "dark"), root);
      });
      const selector = '[data-testid="source-tree-input"]';
      await poll(
        {
          description: "source tree",
          ready: () => !!root.querySelector(selector),
        },
        highlightedSourceTree(root),
      );
      const tree = root.querySelector(selector)!;
      expect(
        Array.from(
          tree.querySelectorAll("pre.source-tree-block"),
          (pre) => pre.textContent,
        ),
      ).toEqual(
        keepsWrapper
          ? [
              "bash -c 'python3 - <<PY\n",
              "print(7)\n",
              `PY'${suffix}\nouter\nDOC`,
            ]
          : [command],
      );
      const bodyBlocks = Array.from(
        tree.querySelectorAll("pre.source-tree-block"),
      ).filter((block) => block.textContent === "print(7)\n");
      expect(bodyBlocks).toHaveLength(keepsWrapper ? 1 : 0);
      expect(
        root.querySelector('[data-testid="semantic-shell-script"]') !== null,
      ).toBe(keepsWrapper);
    }),
);

const scopePython = "bash -c 'python3 - <<PY\nprint(7)\nPY'";
const scopeMarkdown = 'bash -c "cat > scope.md <<MD\n# Scope sibling\nMD"';
const scopeCommands = [
  [
    "ordinary pipe-stderr before AND",
    `${scopePython} | cat |& true && true`,
    false,
  ],
  [
    "header pipe-stderr before AND",
    `${scopePython} | cat <<DOC |& true && true\nouter\nDOC`,
    false,
  ],
  [
    "ordinary OR after a pipeline",
    `${scopePython} | cat | true || true && true`,
    false,
  ],
  [
    "header OR after a pipeline",
    `${scopePython} | cat <<DOC | true || true && true\nouter\nDOC`,
    false,
  ],
  ["ordinary pipe-stderr after AND", `${scopePython} && cat >x |& true`, true],
  [
    "header pipe-stderr after AND",
    "python3 - <<PY && cat >x |& true\nprint(7)\nPY",
    true,
  ],
  [
    "zsh-wrapped pipe-stderr before AND",
    `zsh -lc "${scopePython} | cat |& true && true"`,
    false,
  ],
] as const;

it.for(scopeCommands)(
  "renders the sibling and applies statement operator scope for %s",
  ([, source, keepsPython], context) =>
    run(context, async ({ root, poll }) => {
      const command = source + "\n" + scopeMarkdown;
      void act(() => {
        render(toolInput(command, "dark"), root);
      });
      const heading = `${treeSelector} .source-tree-rich-block h1`;
      await poll(
        stepAfterReady({
          description: "rich Markdown sibling",
          ready: () => root.querySelector(heading) !== null,
        }),
      );
      expect(root.querySelector(heading)?.textContent).toBe("Scope sibling");
      const bodyBlocks = Array.from(
        root.querySelectorAll(`${treeSelector} > pre.source-tree-block`),
      ).filter((block) => block.textContent === "print(7)\n");
      expect(bodyBlocks).toHaveLength(keepsPython ? 1 : 0);
      expect(
        root.querySelector('[data-testid="semantic-shell-script"]') !== null,
      ).toBe(keepsPython);
    }),
);

it("renders a piped Python heredoc inside the script wrapper", (context) =>
  run(context, async ({ root, poll }) => {
    const command = "cat <<'EOF' | python3\nprint(1)\nEOF";
    void act(() => {
      render(toolInput(command, "dark"), root);
    });
    const script = '[data-testid="semantic-shell-script"]';
    await poll(
      {
        description:
          "separate Python heredoc block in the shell script wrapper",
        ready: () =>
          Array.from(
            root.querySelectorAll(`${script} pre.source-tree-block`),
          ).some((block) => block.textContent === "print(1)\n"),
      },
      highlightedSourceTree(root),
    );
  }));

it("keeps a rich heredoc visible across uncached streaming deltas", (context) =>
  run(context, async ({ root, poll }) => {
    const first = "cat > a.md <<'A'\n# a\nA\n";
    const partial = first + "cat > b.md <<'B'\n# par";
    const complete = partial + "tial\nB";
    const show = (command: string) => {
      render(
        <ThemeContext.Provider value="dark">
          <ToolCall
            name="Bash"
            driver="claude"
            toolUseId="tool-stream-prefix"
            input={{ command }}
            streaming
          />
        </ThemeContext.Provider>,
        root,
      );
    };
    const headings = () =>
      Array.from(
        root.querySelectorAll(`${treeSelector} > .source-tree-rich-block h1`),
        (heading) => heading.textContent,
      );
    await actStep(() => {
      show(first);
    });
    await poll(
      stepAfterReady({
        description: "the initial Markdown heredoc",
        ready: () => headings()[0] === "a",
      }),
    );

    const writeText = vi
      .fn<(text: string) => Promise<void>>()
      .mockResolvedValue(undefined);
    const clipboard = Object.getOwnPropertyDescriptor(navigator, "clipboard");
    Object.defineProperty(navigator, "clipboard", {
      configurable: true,
      value: { writeText },
    });
    const program = toolProgram("bash");
    const load = parser.loadParsedShellDocument;
    const delays = new Map(
      [partial, complete].map((command) => {
        let release!: () => void;
        const pending = new Promise<void>((resolve) => {
          release = resolve;
        });
        return [command, { pending, release }] as const;
      }),
    );
    vi.spyOn(parser, "loadParsedShellDocument").mockImplementation(
      async (command) => {
        await delays.get(command)?.pending;
        return load(command);
      },
    );

    const header = "cat > a.md <<'A'\n";
    const secondHeader = "A\ncat > b.md <<'B'\n";
    const checkFrame = (command: string, expectedBlocks: string[]) => {
      const blocks = Array.from(
        root.querySelectorAll(`${treeSelector} > .source-tree-block`),
      );
      expect(
        blocks.map((block) =>
          block.matches(".source-tree-rich-block")
            ? block.querySelector("h1")?.textContent
            : block.textContent,
        ),
      ).toEqual(expectedBlocks);
      writeText.mockClear();
      root
        .querySelector<HTMLButtonElement>(`${treeSelector} > button`)!
        .click();
      expect(writeText).toHaveBeenLastCalledWith(command);
    };

    try {
      const frames = [
        {
          command: partial,
          pending: [header, "a", "A\n"],
          ready: [header, "a", secondHeader, "par"],
        },
        {
          command: complete,
          pending: [header, "a", secondHeader, "par"],
          ready: [header, "a", secondHeader, "partial", "B"],
        },
      ];
      let renderedCommand = first;
      for (const { command, pending, ready } of frames) {
        expect(
          getCachedEmbeddedAnalysis(program, command, "streaming"),
        ).toBeUndefined();
        await actStep(() => {
          show(command);
          checkFrame(renderedCommand, pending);
        });
        await act(async () => {
          checkFrame(renderedCommand, pending);
          delays.get(command)!.release();
          await analyzeEmbedded(program, command, "streaming");
        });
        await poll(
          stepAfterReady({
            description: "the analyzed streaming delta",
            ready: () => headings().at(-1) === ready[3],
          }),
        );
        await actStep(() => {
          checkFrame(command, ready);
        });
        renderedCommand = command;
      }
    } finally {
      for (const delay of delays.values()) delay.release();
      if (clipboard) Object.defineProperty(navigator, "clipboard", clipboard);
      else Reflect.deleteProperty(navigator, "clipboard");
    }
  }));

it("keeps a completed file heredoc highlighted while classifying a streaming append", (context) =>
  run(context, async ({ root, poll }) => {
    const first = `cat > stream-first.py <<'FIRST'\n${pythonBody}\nFIRST\n`;
    const appended = first + "cat > stream-next.py <<'NEXT'\nprint(2)\nNEXT";
    const show = (command: string) => {
      render(
        <ThemeContext.Provider value="dark">
          <ToolCall
            name="Bash"
            driver="claude"
            toolUseId="tool-stream-highlighted-file"
            input={{ command, cwd: "/tmp" }}
            streaming
          />
        </ThemeContext.Provider>,
        root,
      );
    };
    const write = '[data-testid="semantic-shell-write"]';
    const body = `${treeSelector} > .source-tree-rich-block pre`;
    await actStep(() => {
      show(first);
    });
    await poll({
      description: "the initial highlighted semantic write",
      ready: () =>
        root.querySelector(write) !== null && coloredPre(root, body).ready(),
    });
    const initialBody = root.querySelector(body)!;
    expect(initialBody.textContent).toBe(pythonBody + "\n");
    const colors = characterColors(initialBody);
    expect(new Set(colors.filter(Boolean)).size).toBeGreaterThan(1);

    let release!: () => void;
    const pending = new Promise<void>((resolve) => {
      release = resolve;
    });
    const load = parser.loadParsedShellDocument;
    vi.spyOn(parser, "loadParsedShellDocument").mockImplementation(
      async (command) => {
        if (command === appended) await pending;
        return load(command);
      },
    );
    const expectRetainedBody = () => {
      const currentBody = root.querySelector(body);
      expect(currentBody === initialBody).toBe(true);
      expect(currentBody!.textContent).toBe(pythonBody + "\n");
      expect(characterColors(currentBody!)).toEqual(colors);
    };
    try {
      await actStep(() => {
        show(appended);
        expect(root.querySelector(write)).toBeNull();
        expectRetainedBody();
      });
      expect(root.querySelector(write)).toBeNull();
      expectRetainedBody();
      const tree = root.querySelector(treeSelector)!;
      expect(getComputedStyle(tree.parentElement!).display).toBe("contents");
      expect(getComputedStyle(tree).marginTop).toBe("10px");

      await actStep(release);
      await poll(
        stepAfterReady({
          description:
            "the restored semantic write containing both file bodies",
          ready: () => root.querySelectorAll(`${write} ${body}`).length === 2,
        }),
      );
      expectRetainedBody();
      expect(getComputedStyle(root.querySelector(write)!).marginTop).toBe(
        "10px",
      );
    } finally {
      release();
    }
  }));

function delayedShellParses(commands: readonly string[]) {
  const delays = commands.map((command) => {
    let release!: () => void;
    const pending = new Promise<void>((resolve) => {
      release = resolve;
    });
    return { command, pending, release };
  });
  const queued = [...delays];
  const load = parser.loadParsedShellDocument;
  const calls = vi
    .spyOn(parser, "loadParsedShellDocument")
    .mockImplementation(async (command) => {
      const index = queued.findIndex((delay) => delay.command === command);
      if (index >= 0) await queued.splice(index, 1)[0]!.pending;
      return load(command);
    });
  return { calls, delays };
}

it.for(["invalid", "in-flight", "evicted", "out-of-order", "null"] as const)(
  "settles source-tree frames in order for %s",
  (scenario, context) =>
    run(context, async ({ root, poll }) => {
      const original =
        scenario === "invalid"
          ? "cat > pipe-invalid.ts <<'EOF'\nx"
          : `echo pipe-original-${scenario}`;
      const latest = {
        invalid: original,
        "in-flight": "cat > pipe-in-flight.ts <<'EOF'\nx",
        evicted: original,
        "out-of-order": "echo pipe-latest-out-of-order",
        null: "echo 'pipe-null",
      }[scenario];
      const older = "echo pipe-older-frame";
      type Mode = "streaming" | "final";
      const observe =
        vi.fn<(frame: ReturnType<typeof useSourceTree>) => void>();
      function Probe({ text, mode }: { text: string; mode: Mode }) {
        observe(useSourceTree("bash", text, mode));
        return null;
      }

      const show = (text: string, mode: Mode) => {
        render(<Probe text={text} mode={mode} />, root);
      };
      const rendered = () => observe.mock.lastCall?.[0];
      const program = toolProgram("bash");
      await actStep(() => {
        show(original, "streaming");
      });
      await poll({
        description: "the original streaming tree",
        ready: () => rendered()?.analysis?.flow.text === original,
      });
      const previous = rendered();

      if (scenario === "evicted") {
        for (let index = 0; index < 8; index++)
          await analyzeEmbedded(
            program,
            `echo pipe-eviction-${index}`,
            "final",
          );
      }
      expect(
        getCachedEmbeddedAnalysis(program, latest, "final"),
      ).toBeUndefined();

      const pendingText = scenario === "out-of-order" ? older : latest;
      const { calls, delays } = delayedShellParses(
        scenario === "in-flight" ? [pendingText, latest] : [pendingText],
      );
      try {
        if (scenario === "in-flight" || scenario === "out-of-order") {
          await actStep(() => {
            show(pendingText, "streaming");
            expect(rendered()).toBe(previous);
          });
          expect(calls).toHaveBeenCalledWith(pendingText);

          if (scenario === "out-of-order") {
            const cached = await analyzeEmbedded(program, latest, "final");
            observe.mockClear();
            await actStep(() => {
              show(latest, "final");
              expect(observe.mock.calls[0]?.[0].analysis?.flow).toBe(cached);
            });
            const completed = rendered();
            expect(completed?.text).toBe(latest);
            await act(async () => {
              delays[0]!.release();
              await analyzeEmbedded(program, older, "streaming");
            });
            expect(rendered()).toBe(completed);
            return;
          }

          observe.mockClear();
          await actStep(() => {
            show(latest, "final");
            expect(rendered()).toBe(previous);
          });
          expect(
            calls.mock.calls.filter(([text]) => text === latest),
          ).toHaveLength(1);
          await actStep(delays[0]!.release);
          await poll({
            description: "the repaired streaming tree while final is held",
            ready: () => rendered()?.analysis?.flow.text === latest,
          });
          await poll({
            description: "the queued final parse to start",
            steps: 50,
            ready: () =>
              calls.mock.calls.filter(([text]) => text === latest).length === 2,
          });
          await actStep(delays[1]!.release);
          await poll({
            description: "the flat invalid final frame",
            ready: () =>
              rendered()?.text === latest && rendered()?.analysis === null,
          });
          const frames = observe.mock.calls.map(([frame]) => frame);
          const streamingIndex = frames.findIndex(
            (frame) => frame.analysis?.flow.text === latest,
          );
          expect(streamingIndex).toBeGreaterThanOrEqual(0);
          expect(
            frames
              .slice(streamingIndex)
              .every((frame) => frame.text === latest),
          ).toBe(true);
          return;
        }

        observe.mockClear();
        await actStep(() => {
          show(latest, "final");
          expect(rendered()).toBe(previous);
        });
        expect(calls).toHaveBeenCalledWith(latest);
        await act(async () => {
          delays.at(-1)!.release();
          await analyzeEmbedded(program, latest, "final");
        });
        const flat = scenario === "invalid" || scenario === "null";
        await poll({
          description: "the completed final frame",
          ready: () => {
            const frame = rendered();
            return (
              frame !== previous &&
              frame?.text === latest &&
              (frame.analysis?.flow.text ?? null) === (flat ? null : latest)
            );
          },
        });
        if (!flat) {
          expect(
            observe.mock.calls.every(([frame]) => frame.analysis !== null),
          ).toBe(true);
        }
      } finally {
        for (const delay of delays) delay.release();
        calls.mockRestore();
      }
    }),
);

it("skips superseded streaming source-tree frames", (context) =>
  run(context, async ({ root, poll }) => {
    const [first, second, third, latest] = ["a", "ab", "abc", "abcd"].map(
      (body) => `cat > coalesced.md <<EOF\n# ${body}`,
    ) as [string, string, string, string];
    const { calls, delays } = delayedShellParses([first]);
    const observe = vi.fn<(frame: ReturnType<typeof useSourceTree>) => void>();
    function Probe({ text }: { text: string }) {
      observe(useSourceTree("bash", text, "streaming"));
      return null;
    }

    try {
      for (const text of [first, second, third, latest]) {
        expect(
          getCachedEmbeddedAnalysis(toolProgram("bash"), text, "streaming"),
        ).toBeUndefined();
        await actStep(() => {
          render(<Probe text={text} />, root);
        });
      }
      expect(calls.mock.calls).toEqual([[first]]);
      expect(observe.mock.calls.map(([frame]) => frame)).toEqual(
        [first, second, third, latest].map((text) => ({
          text,
          analysis: null,
        })),
      );

      await actStep(delays[0]!.release);
      await poll({
        description: "the latest streaming source tree",
        ready: () => observe.mock.lastCall?.[0].analysis?.flow.text === latest,
      });
      expect(calls).toHaveBeenCalledWith(latest);
      const skipped = [second, third].flatMap((text) => {
        const { cut, closer } = shellTailRepair(text)!;
        return [text, text.slice(0, cut) + closer];
      });
      for (const text of skipped) expect(calls).not.toHaveBeenCalledWith(text);
    } finally {
      delays[0]!.release();
    }
  }));

it.for([
  { name: "valid", latest: "echo burst-finished", flat: false },
  { name: "invalid", latest: "cat > x.ts <<'EOF'\nx", flat: true },
])(
  "settles the $name final frame after a streaming burst",
  ({ name, latest, flat }, context) =>
    run(context, async ({ root, poll }) => {
      const first = `echo burst-start-${name}`;
      const { delays } = delayedShellParses([first]);
      const analyses = vi.spyOn(embeddedFlow, "analyzeEmbedded");
      const observe =
        vi.fn<(frame: ReturnType<typeof useSourceTree>) => void>();
      function Probe({
        text,
        mode,
      }: {
        text: string;
        mode: "streaming" | "final";
      }) {
        observe(useSourceTree("bash", text, mode));
        return null;
      }

      try {
        for (const text of [first, `${first}-middle`, latest]) {
          await actStep(() => {
            render(<Probe text={text} mode="streaming" />, root);
          });
        }
        await actStep(delays[0]!.release);
        await poll({
          description: "the last streaming tree",
          ready: () =>
            observe.mock.lastCall?.[0].analysis?.flow.text === latest,
        });

        const streaming = observe.mock.lastCall?.[0];
        observe.mockClear();
        analyses.mockClear();
        await actStep(() => {
          render(<Probe text={latest} mode="final" />, root);
          if (!flat) {
            const final = observe.mock.calls[0]?.[0];
            expect(final).not.toBe(streaming);
            expect(final?.analysis?.flow).toBe(streaming?.analysis?.flow);
          }
        });
        if (flat) {
          await poll({
            description: "the flat invalid final frame",
            ready: () => {
              const frame = observe.mock.lastCall?.[0];
              return frame?.text === latest && frame.analysis === null;
            },
          });
        } else {
          expect(analyses).not.toHaveBeenCalled();
        }
      } finally {
        delays[0]!.release();
      }
    }),
);

it("drops a queued source-tree analysis on unmount", (context) =>
  run(context, async ({ root }) => {
    const first = "echo unmount-in-flight";
    const queued = "echo unmount-queued";
    const { calls, delays } = delayedShellParses([first]);
    function Probe({ text }: { text: string }) {
      useSourceTree("bash", text, "streaming");
      return null;
    }

    try {
      await actStep(() => {
        render(<Probe text={first} />, root);
      });
      await actStep(() => {
        render(<Probe text={queued} />, root);
      });
      expect(calls.mock.calls).toEqual([[first]]);
      await actStep(() => {
        render(null, root);
      });
      await act(async () => {
        delays[0]!.release();
        await analyzeEmbedded(toolProgram("bash"), first, "streaming");
      });
      await actStep();
      expect(calls.mock.calls).toEqual([[first]]);
    } finally {
      delays[0]!.release();
    }
  }));

it.for(["streaming", "final"] as const)(
  "renders a cached %s update on the first render",
  (mode, context) =>
    run(context, async ({ root }) => {
      const first = `cat > cached-${mode}.ts <<'EOF'\nx`;
      const next = mode === "final" ? first : first + "y";
      const program = toolProgram("bash");
      const streaming = await analyzeEmbedded(program, first, "streaming");
      const cached = await analyzeEmbedded(program, next, mode);
      expect(streaming).not.toBeNull();
      if (mode === "final") expect(cached).toBeNull();
      else expect(cached?.text).toBe(next);

      const observe =
        vi.fn<(frame: ReturnType<typeof useSourceTree>) => void>();
      function Probe({
        text,
        mode,
      }: {
        text: string;
        mode: "streaming" | "final";
      }) {
        observe(useSourceTree("bash", text, mode));
        return null;
      }

      await actStep(() => {
        render(<Probe text={first} mode="streaming" />, root);
        expect(observe.mock.calls[0]?.[0].analysis?.flow).toBe(streaming);
      });

      observe.mockClear();
      await actStep(() => {
        render(<Probe text={next} mode={mode} />, root);
        const firstFrame = observe.mock.calls[0]?.[0];
        expect(firstFrame?.text).toBe(next);
        expect(firstFrame?.analysis?.flow ?? null).toBe(cached);
      });
    }),
);

it("shows and copies the latest raw command before any source-tree analysis completes", (context) =>
  run(context, async ({ root, poll }) => {
    const first = "echo initial-raw";
    const appended = first + "-append";
    const raw = '[data-testid="shell-command-raw"]';
    const program = toolProgram("bash");
    const show = (command: string) => {
      render(
        <HighlightGateContext.Provider value={false}>
          <ToolCall
            name="Bash"
            driver="claude"
            toolUseId="tool-stream-initial-raw"
            input={{ command }}
            streaming
          />
        </HighlightGateContext.Provider>,
        root,
      );
    };

    let release!: () => void;
    const pending = new Promise<void>((resolve) => {
      release = resolve;
    });
    const analyses = vi.spyOn(embeddedFlow, "analyzeEmbedded");
    const load = parser.loadParsedShellDocument;
    const calls = vi
      .spyOn(parser, "loadParsedShellDocument")
      .mockImplementation(async (command) => {
        if (command === first || command === appended) await pending;
        return load(command);
      });
    try {
      await actStep(() => {
        show(first);
        expect(root.querySelector(raw)?.textContent).toBe(first);
      });
      expect(calls).toHaveBeenCalledWith(first);
      await actStep(() => {
        show(appended);
        expect(root.querySelector(raw)?.textContent).toBe(appended);
        expect(root.querySelector(treeSelector)).toBeNull();
      });
      expect(analyses).not.toHaveBeenCalledWith(program, appended, "streaming");
      expect(
        getCachedEmbeddedAnalysis(program, first, "streaming"),
      ).toBeUndefined();
      expect(
        getCachedEmbeddedAnalysis(program, appended, "streaming"),
      ).toBeUndefined();
      await expectCopiedCommand(root, appended, `.code-pre-wrap:has(> ${raw})`);
      await actStep(release);
      await poll({
        description: "the appended source tree",
        ready: () =>
          Array.from(
            root.querySelectorAll(`${treeSelector} pre`),
            (pre) => pre.textContent,
          ).join("") === appended,
      });
    } finally {
      release();
      calls.mockRestore();
    }
  }));

it("renders and copies an open streaming heredoc and shows raw input on completion", (context) =>
  run(context, async ({ root, poll }) => {
    const command = "cat > component-stream.ts <<'EOF'\nconst streamed = 1;";
    const raw = '[data-testid="shell-command-raw"]';
    const show = (streaming: boolean) => {
      render(
        <ThemeContext.Provider value="dark">
          <ToolCall
            name="Bash"
            driver="claude"
            toolUseId="tool-stream-open-heredoc"
            input={{ command }}
            streaming={streaming}
          />
        </ThemeContext.Provider>,
        root,
      );
    };

    await actStep(() => {
      show(true);
    });
    await poll(
      stepAfterReady({
        description: "the open heredoc source tree",
        ready: () => root.querySelector(treeSelector) !== null,
      }),
    );
    expect(root.querySelector(raw)).toBeNull();
    expect(
      Array.from(
        root.querySelectorAll(`${treeSelector} pre`),
        (block) => block.textContent,
      ).join(""),
    ).toBe(command);
    await expectCopiedCommand(root, command);

    await actStep(() => {
      show(false);
      expect(root.querySelector(raw)).toBeNull();
    });
    await poll({
      description: "raw command after final analysis",
      ready: () => root.querySelector(raw)?.textContent === command,
    });
    expect(root.querySelector(treeSelector)).toBeNull();
  }));
