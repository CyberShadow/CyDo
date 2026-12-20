// @vitest-environment jsdom
import { render } from "preact";
import { act } from "preact/test-utils";
import { beforeEach, expect, it, vi } from "vitest";
import { HighlightGateContext } from "../highlight";
import * as highlightBackend from "../highlightBackend.inProcess";
import { buildFlowSourceTree } from "../lib/contentFlow";
import { analyzeEmbedded, toolProgram } from "../lib/embeddedFlow";
import type { SourceNode } from "../lib/sourceTree";
import {
  actPoll,
  actStep,
  ownedRoots,
  stepAfterReady,
} from "../test-support/preactAct";
import { ThemeContext, type Theme } from "../useTheme";
import { SourceNodeView } from "./SourceNodeView";
import { configureInstalledBytesParser } from "./ToolCall.shellSourceTree.fixture";

const { codeToTokens } = vi.hoisted(() => ({
  codeToTokens: vi.fn(
    (text: string, { lang, theme }: { lang: string; theme: string }) => {
      const color =
        theme === "github-light"
          ? "#0000ff"
          : lang === "javascript"
            ? "#008000"
            : "#ff0000";
      let offset = 0;
      const tokens = text.split("\n").map((content) => {
        const token = { content, offset, color };
        offset += content.length + 1;
        return [token];
      });
      return { tokens };
    },
  ),
}));

vi.mock("shiki", () => ({
  createHighlighter: () =>
    Promise.resolve({
      loadLanguage: () => Promise.resolve(),
      codeToTokens,
    }),
}));

const roots = ownedRoots();
const red = "rgb(255, 0, 0)";
const green = "rgb(0, 128, 0)";
const blue = "rgb(0, 0, 255)";

beforeEach(() => {
  codeToTokens.mockClear();
});

function shellTree(sources: string[], language: string, suffix: string) {
  const root: SourceNode = { language: "bash", text: "", segments: [] };
  for (const text of sources) {
    const start = root.text.length;
    const end = start + text.length;
    root.text += text + "\n";
    root.segments.push(
      {
        kind: "embed",
        span: { start, end },
        projection: {
          points: [
            { child: 0, parent: 0 },
            { child: text.length, parent: text.length },
          ],
        },
        content: {
          language,
          text,
          segments: [{ kind: "text", span: { start: 0, end: text.length } }],
        },
      },
      { kind: "text", span: { start: end, end: end + 1 } },
    );
  }
  const start = root.text.length;
  root.text += suffix;
  root.segments.push({ kind: "text", span: { start, end: root.text.length } });
  return root;
}

function sourceView() {
  const container = roots.create();

  function view(
    sources: string[] | SourceNode,
    {
      language = "python",
      theme = "dark",
      gate = true,
      suffix = "#",
    }: {
      language?: string;
      theme?: Theme;
      gate?: boolean;
      suffix?: string;
    } = {},
  ) {
    const root = Array.isArray(sources)
      ? shellTree(sources, language, suffix)
      : sources;
    return (
      <ThemeContext.Provider value={theme}>
        <HighlightGateContext.Provider value={gate}>
          <SourceNodeView
            root={root}
            copyText={root.text}
            externalRootHighlight={{ tokens: null, pending: false }}
          />
        </HighlightGateContext.Provider>
      </ThemeContext.Provider>
    );
  }

  function embed(index = 0) {
    return container.querySelectorAll<HTMLElement>(
      '[data-testid="source-projected-inline"]',
    )[index]!;
  }

  function colors(index = 0) {
    return Array.from(
      embed(index).querySelectorAll<HTMLSpanElement>("span[style]"),
    )
      .filter((span) => span.style.color)
      .map((span) => ({ text: span.textContent, color: span.style.color }));
  }

  const pending = (index = 0) => embed(index).closest(".syntax-code") !== null;

  function settled(count = 1) {
    return actPoll({
      description: "settled embedded syntax highlighting",
      ready: () =>
        Array.from({ length: count }, (_, index) => index).every(
          (index) => colors(index).length > 0 && !pending(index),
        ),
    });
  }

  return { container, view, embed, colors, pending, settled };
}

it("keeps an unchanged embed colored when text is appended after it", async () => {
  const source = sourceView();
  roots.render(source.view(["print(1)"]), source.container);
  await source.settled();

  void act(() => {
    render(source.view(["print(1)"], { suffix: "# more" }), source.container);
    expect(source.container.querySelector("pre")!.textContent).toBe(
      "print(1)\n# more",
    );
    expect(source.colors()).toEqual([{ text: "print(1)", color: red }]);
    expect(source.pending()).toBe(false);
  });
  // Reusing the exact tokens still reconciles the highlighted sources.
  await actPoll(
    stepAfterReady({
      description: "retained embedded highlighting",
      ready: () => !source.pending(),
    }),
  );
});

it("dims the growing embed while keeping its colored rows and row prefix", async () => {
  const source = sourceView();
  const grown = "import sys\nprint(12)\npass";
  roots.render(source.view(["import sys\nprint(1"]), source.container);
  await source.settled();

  await actStep(() => {
    render(source.view([grown]), source.container);
    expect(source.embed().textContent).toBe(grown);
    expect(source.colors()).toEqual([
      { text: "import sys", color: red },
      { text: "print(1", color: red },
    ]);
    expect(source.pending()).toBe(true);
  });

  await source.settled();
  expect(source.colors()).toEqual([
    { text: "import sys", color: red },
    { text: "print(12)", color: red },
    { text: "pass", color: red },
  ]);
});

it("shows a mid-source edit plain while its highlighting is pending", async () => {
  const source = sourceView();
  const edited = "import sys\nprint(2)\npass";
  roots.render(source.view(["import sys\nprint(1)\npass"]), source.container);
  await source.settled();

  await actStep(() => {
    render(source.view([edited]), source.container);
    expect(source.embed().textContent).toBe(edited);
    expect(source.colors()).toEqual([]);
  });

  await source.settled();
  expect(source.colors()).toEqual([
    { text: "import sys", color: red },
    { text: "print(2)", color: red },
    { text: "pass", color: red },
  ]);
});

it.each([
  { setting: "language", options: { language: "javascript" }, color: green },
  { setting: "theme", options: { theme: "light" }, color: blue },
] as const)(
  "does not reuse embed colors after a $setting change",
  async ({ options, color }) => {
    const source = sourceView();
    roots.render(source.view(["print(1)"]), source.container);
    await source.settled();

    await actStep(() => {
      render(source.view(["print(1)"], options), source.container);
      expect(source.colors()).toEqual([]);
    });

    await source.settled();
    expect(source.colors()).toEqual([{ text: "print(1)", color }]);
  },
);

it("does not tokenize an embed until the highlight gate opens", async () => {
  const source = sourceView();
  await actStep(() => {
    render(source.view(["print(1)"], { gate: false }), source.container);
  });
  await actStep();
  expect(source.embed().textContent).toBe("print(1)");
  expect(source.colors()).toEqual([]);
  expect(codeToTokens).not.toHaveBeenCalled();

  await actStep(() => {
    render(source.view(["print(1)"]), source.container);
  });
  await source.settled();
  expect(source.colors()).toEqual([{ text: "print(1)", color: red }]);
});

it.each(["gate close", "unmount", "code change"])(
  "aborts pending embed highlighting on %s and leaves the view unchanged",
  async (change) => {
    const tokenize = vi.spyOn(highlightBackend, "tokenize").mockImplementation(
      (_code, _lang, _theme, signal) =>
        new Promise((_resolve, reject) => {
          signal!.addEventListener(
            "abort",
            () => {
              reject(new Error("tokenization aborted"));
            },
            {
              once: true,
            },
          );
        }),
    );
    const source = sourceView();
    const root = shellTree(["print(1)"], "python", "#");

    try {
      await act(() => {
        render(source.view(root), source.container);
      });
      expect(tokenize).toHaveBeenCalledTimes(1);
      const signal = tokenize.mock.calls[0]![3]!;
      expect(signal.aborted).toBe(false);
      expect(source.pending()).toBe(true);

      const markup = source.container.innerHTML;
      const expectedMarkup =
        change === "unmount"
          ? ""
          : markup.replaceAll(
              "print(1)",
              change === "code change" ? "print(2)" : "print(1)",
            );
      await act(() => {
        render(
          change === "unmount"
            ? null
            : source.view(change === "code change" ? ["print(2)"] : root, {
                gate: change !== "gate close",
              }),
          source.container,
        );
      });
      expect(signal.aborted).toBe(true);
      await actStep();
      expect(source.container.innerHTML).toBe(expectedMarkup);
    } finally {
      await act(() => {
        render(null, source.container);
      });
      tokenize.mockRestore();
    }
  },
);

it.each([
  ["print", "print(1"],
  ["print(1", "print"],
])("uses the longest of the prefixes %s and %s", async (first, second) => {
  const source = sourceView();
  roots.render(source.view([first, second]), source.container);
  await source.settled(2);

  void act(() => {
    render(source.view(["print(12)"]), source.container);
    expect(source.colors()).toEqual([{ text: "print(1", color: red }]);
    expect(source.pending()).toBe(true);
  });
  await source.settled();
});

it("computes the key once for a source shared by many pieces", async () => {
  configureInstalledBytesParser();
  const inner = Array.from({ length: 20 }, (_, i) => `python -c x=${i}`).join(
    "; ",
  );
  const command = "bash -c '" + inner + "'";
  const flow = await analyzeEmbedded(toolProgram("bash"), command);
  if (!flow) throw new Error("Missing shell analysis");

  const root = roots.create();
  const tree = buildFlowSourceTree(flow);
  const stringify = JSON.stringify;
  let serializations = 0;
  const spy = vi
    .spyOn(JSON, "stringify")
    .mockImplementation((value, ...args) => {
      if (Array.isArray(value) && value[0] === "bash" && value[1] === inner)
        serializations++;
      return stringify(value, ...args);
    });
  try {
    await actStep(() => {
      render(
        <HighlightGateContext.Provider value={false}>
          <SourceNodeView
            root={tree}
            copyText={command}
            externalRootHighlight={{ tokens: null, pending: false }}
          />
        </HighlightGateContext.Provider>,
        root,
      );
      expect(root.querySelector("pre")!.textContent).toBe(command);
      expect(root.querySelectorAll('[data-language="python"]')).toHaveLength(
        20,
      );
      expect(serializations).toBe(1);
    });
  } finally {
    spy.mockRestore();
  }
});

it("keeps an exact match settled when a shorter prefix also matches", async () => {
  const source = sourceView();
  roots.render(source.view(["print(1)", "print"]), source.container);
  await source.settled(2);

  await actStep(() => {
    render(source.view(["print(1)", "print(12)"]), source.container);
    expect(source.colors()).toEqual([{ text: "print(1)", color: red }]);
    expect(source.pending()).toBe(false);
    expect(source.pending(1)).toBe(true);
  });

  await source.settled(2);
  expect(source.colors()).toEqual([{ text: "print(1)", color: red }]);
  expect(source.pending()).toBe(false);
});
