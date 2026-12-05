import { toolOutput } from "./contentFlow";
import { describe, expect, it } from "vitest";
import {
  buildFlowSourceTree,
  clipFlowSources,
  isFileWriteFlow,
  resolveFlowLanguage,
  type FlowSink,
  type FlowSource,
} from "./contentFlow";
import { buildSourceRenderPieces } from "./sourceTreeRenderPlan";

function file(
  path: string,
  mode: "overwrite" | "append" = "overwrite",
): FlowSink {
  return { kind: "file", path, mode };
}

function fragment(path: string): FlowSink {
  return { kind: "file-fragment", path };
}

describe("resolveFlowLanguage", () => {
  it.each<{
    name: string;
    sinks: FlowSink[];
    language: string;
    filePath?: string;
  }>([
    {
      name: "a single typed file",
      sinks: [file("doc.md")],
      language: "markdown",
      filePath: "doc.md",
    },
    {
      name: "a program",
      sinks: [
        {
          kind: "program",
          language: "python",
          channel: "stdin",
          output: toolOutput,
        },
      ],
      language: "python",
    },
    { name: "discard", sinks: [{ kind: "discard" }], language: "text" },
    {
      name: "tool output",
      sinks: [{ kind: "tool-output" }],
      language: "text",
    },
    { name: "an unknown sink", sinks: [{ kind: "unknown" }], language: "text" },
    {
      name: "different files with the same language",
      sinks: [file("a.md"), file("b.md")],
      language: "markdown",
    },
    {
      name: "files with conflicting languages",
      sinks: [file("a.md"), file("b.py")],
      language: "text",
    },
    {
      name: "an untyped file alongside a typed file",
      sinks: [file("log.txt"), file("doc.md")],
      language: "markdown",
      filePath: "doc.md",
    },
    {
      name: "the same path twice",
      sinks: [file("doc.md"), file("doc.md", "append")],
      language: "markdown",
      filePath: "doc.md",
    },
    {
      name: "a program and a file with the same language",
      sinks: [
        file("main.py"),
        {
          kind: "program",
          language: "python",
          channel: "argv",
          output: toolOutput,
        },
      ],
      language: "python",
    },
    {
      name: "a typed fragment",
      sinks: [fragment("a.md")],
      language: "markdown",
    },
    {
      name: "a file and a fragment for the same path",
      sinks: [file("x.svg"), fragment("x.svg")],
      language: "xml",
    },
    {
      name: "fragments with the same language",
      sinks: [fragment("a.md"), fragment("b.md")],
      language: "markdown",
    },
    {
      name: "fragments with conflicting languages",
      sinks: [fragment("a.md"), fragment("b.py")],
      language: "text",
    },
    {
      name: "an untyped fragment",
      sinks: [fragment("notes")],
      language: "text",
    },
  ])("resolves $name", ({ sinks, language, filePath }) => {
    expect(resolveFlowLanguage(sinks)).toEqual({
      language,
      document: filePath === undefined ? null : { filePath },
    });
  });
});

describe("isFileWriteFlow", () => {
  it.each([
    { name: "only a fragment", sinks: [fragment("a.md")] },
    {
      name: "a file and a fragment",
      sinks: [file("a.md"), fragment("a.md")],
    },
  ])("rejects $name as a whole-file write", ({ sinks }) => {
    expect(isFileWriteFlow(sinks)).toBe(false);
  });
});

function literal(start: number, text: string, language: string): FlowSource {
  return {
    span: { start, end: start + text.length },
    layout: "inline",
    origin: { language: "bash", construct: "command-wrapper-payload" },
    value: {
      text,
      projection: {
        points: [
          { child: 0, parent: 0 },
          { child: text.length, parent: text.length },
        ],
      },
    },
    sinks: [{ kind: "program", language, channel: "argv", output: toolOutput }],
    child: null,
  };
}

describe("clipFlowSources", () => {
  it("keeps a source ending at the cut", () => {
    const source = literal(0, "abc", "python");
    const flow = { language: "bash", text: "abc)", sources: [source] };
    expect(clipFlowSources(flow, 3, "abc")).toEqual({
      ...flow,
      text: "abc",
    });
  });

  it("drops a source starting at the cut", () => {
    const flow = {
      language: "bash",
      text: "abcd",
      sources: [literal(3, "d", "python")],
    };
    expect(clipFlowSources(flow, 3, "abc").sources).toEqual([]);
  });

  it("clips an identity-projected value at the cut", () => {
    const flow = {
      language: "bash",
      text: "xabcd",
      sources: [literal(1, "abcd", "python")],
    };
    expect(clipFlowSources(flow, 3, "xab").sources).toEqual([
      literal(1, "ab", "python"),
    ]);
  });

  it("drops a source when the cut splits a decoded escape", () => {
    const flow = {
      language: "bash",
      text: String.raw`a\n`,
      sources: [
        {
          ...literal(0, "a\n", "python"),
          span: { start: 0, end: 3 },
          value: {
            text: "a\n",
            projection: {
              points: [
                { child: 0, parent: 0 },
                { child: 1, parent: 1 },
                { child: 2, parent: 3 },
              ],
            },
          },
        },
      ],
    };
    expect(clipFlowSources(flow, 2, flow.text.slice(0, 2)).sources).toEqual([]);
  });

  it("throws when keeping a source would exceed the real text", () => {
    const flow = {
      language: "bash",
      text: "abc",
      sources: [literal(0, "abc", "python")],
    };
    expect(() => clipFlowSources(flow, 3, "ab")).toThrow();
  });
});

describe("buildFlowSourceTree", () => {
  it.each([
    { name: "an untyped fragment", sinks: [fragment("notes")] },
    {
      name: "conflicting fragments",
      sinks: [fragment("a.md"), fragment("b.py")],
    },
  ])("keeps an inline source for $name in parent text", ({ sinks }) => {
    const text = 'body = "hello"';
    const source = {
      ...literal(text.indexOf("hello"), "hello", "text"),
      origin: { language: "python", construct: "string-literal" },
      sinks: structuredClone(sinks),
    };
    const flow = { language: "python", text, sources: [source] };

    expect(buildFlowSourceTree(flow).segments).toEqual([
      { kind: "text", span: { start: 0, end: text.length } },
    ]);
    expect(flow.sources[0]?.sinks).toEqual(sinks);
  });

  it("embeds the body of a Bash heredoc with an unknown sink as text", () => {
    const body = "payload";
    const text = "command <<EOF\n" + body + "\nEOF";
    const start = text.indexOf(body);
    const tree = buildFlowSourceTree({
      language: "bash",
      text,
      sources: [
        {
          ...literal(start, body, "text"),
          layout: "block",
          origin: { language: "bash", construct: "heredoc-body" },
          sinks: [{ kind: "unknown" }],
        },
      ],
    });

    expect(tree.segments[1]).toMatchObject({
      kind: "embed",
      span: { start, end: start + body.length },
      content: { language: "text", text: body },
    });
  });

  it("selects the widest source at a shared start and skips later overlaps", () => {
    const tree = buildFlowSourceTree({
      language: "bash",
      text: "0123456789",
      sources: [
        literal(7, "7", "json"),
        literal(1, "12", "python"),
        literal(3, "3456", "python"),
        literal(1, "1234", "markdown"),
      ],
    });

    expect(tree.segments).toMatchObject([
      { kind: "text", span: { start: 0, end: 1 } },
      {
        kind: "embed",
        span: { start: 1, end: 5 },
        content: { language: "markdown", text: "1234" },
      },
      { kind: "text", span: { start: 5, end: 7 } },
      {
        kind: "embed",
        span: { start: 7, end: 8 },
        content: { language: "json", text: "7" },
      },
      { kind: "text", span: { start: 8, end: 10 } },
    ]);
  });

  it("projects a nested decoded span back through both enclosing literals", () => {
    const shellText = String.raw`x\ny`;
    const tree = buildFlowSourceTree({
      language: "javascript",
      text: String.raw`run(x\\ny)`,
      sources: [
        {
          ...literal(4, shellText, "bash"),
          span: { start: 4, end: 9 },
          origin: { language: "javascript", construct: "string-literal" },
          value: {
            text: shellText,
            projection: {
              points: [
                { child: 0, parent: 0 },
                { child: 1, parent: 1 },
                { child: 2, parent: 3 },
                { child: 4, parent: 5 },
              ],
            },
          },
          child: {
            language: "bash",
            text: shellText,
            sources: [
              {
                ...literal(1, "\n", "python"),
                span: { start: 1, end: 3 },
                value: {
                  text: "\n",
                  projection: {
                    points: [
                      { child: 0, parent: 0 },
                      { child: 1, parent: 2 },
                    ],
                  },
                },
              },
            ],
          },
        },
      ],
    });

    expect(tree.segments[1]).toMatchObject({
      kind: "embed",
      content: {
        language: "bash",
        text: shellText,
        segments: [
          { kind: "text", span: { start: 0, end: 1 } },
          {
            kind: "embed",
            span: { start: 1, end: 3 },
            content: { language: "python", text: "\n" },
          },
          { kind: "text", span: { start: 3, end: 4 } },
        ],
      },
    });
    expect(buildSourceRenderPieces(tree)).toContainEqual(
      expect.objectContaining({
        language: "python",
        sourceSpan: { start: 5, end: 8 },
      }),
    );
  });

  it.each([
    { layout: "block", language: "markdown", presentation: "rich" },
    { layout: "inline", language: "markdown", presentation: "inline" },
    { layout: "inline", language: "bash", presentation: "inline" },
    { layout: "block", language: "bash", presentation: "inline" },
    { layout: "block", language: "text", presentation: "inline" },
  ] as const)(
    "renders $layout $language content as $presentation",
    ({ layout, language, presentation }) => {
      const text = "# Title\n";
      const tree = buildFlowSourceTree({
        language: "bash",
        text,
        sources: [{ ...literal(0, text, language), layout }],
      });

      expect(tree.segments).toHaveLength(1);
      const segment = tree.segments[0];
      expect(segment).toMatchObject({ kind: "embed", content: { language } });
      expect(
        segment?.kind === "embed" && (segment.presentation?.kind ?? "inline"),
      ).toBe(presentation);
    },
  );
});
