// @vitest-environment jsdom
import { render } from "preact";
import { act } from "preact/test-utils";
import { beforeEach, expect, it, vi } from "vitest";
import {
  HighlightGateContext,
  renderHighlightedRow,
  useHighlightRows,
  type ThemedToken,
} from "./highlight";
import { ThemeContext, type Theme } from "./useTheme";
import { actPoll, actStep, ownedRoots } from "./test-support/preactAct";

const { codeToTokens } = vi.hoisted(() => ({
  codeToTokens: vi.fn((code: string, { theme }: { theme: string }) => {
    let offset = 0;
    return {
      tokens: code.split(/(\r?\n)/).flatMap((row, index) => {
        if (index % 2 !== 0) {
          offset += row.length;
          return [];
        }
        return [
          row.split(/(?= )/).map((content) => {
            const token = {
              content,
              offset,
              color: theme === "github-dark" ? "#ff0000" : "#0000ff",
            };
            offset += content.length;
            return token;
          }),
        ];
      }),
    };
  }),
}));

vi.mock("shiki", () => ({
  createHighlighter: () =>
    Promise.resolve({
      loadLanguage: () => Promise.resolve(),
      codeToTokens,
    }),
}));

function CodeRows({ rows }: { rows: string[] }) {
  const { tokens } = useHighlightRows(rows, "javascript");
  return (
    <pre>
      {rows.map((row, index) => (
        <code key={index}>{renderHighlightedRow(tokens, index, row)}</code>
      ))}
    </pre>
  );
}

const roots = ownedRoots();

beforeEach(() => {
  codeToTokens.mockClear();
});

function observeRows() {
  const root = roots.create();
  let tokens: ThemedToken[][] | null = null;

  function Probe({ rows, lang }: { rows: string[]; lang: string }) {
    tokens = useHighlightRows(rows, lang).tokens;
    return null;
  }

  return {
    root,
    view(
      rows: string[],
      gate: boolean,
      lang = "javascript",
      theme: Theme = "dark",
    ) {
      return (
        <ThemeContext.Provider value={theme}>
          <HighlightGateContext.Provider value={gate}>
            <Probe rows={rows} lang={lang} />
          </HighlightGateContext.Provider>
        </ThemeContext.Provider>
      );
    },
    tokens: () => tokens,
  };
}

it.each([
  { prefix: "head", ending: " body", rowOffset: 6, tailOffset: 15 },
  { prefix: "head\r", ending: " body\r", rowOffset: 7, tailOffset: 17 },
])(
  "keeps the existing colors and adds one plain tail at offset $tailOffset",
  async ({ prefix, ending, rowOffset, tailOffset }) => {
    const partial = "some" + ending;
    const probe = observeRows();
    const color = "#ff0000";
    roots.render(probe.view([prefix, partial], true), probe.root);
    await actPoll({
      description: "initial highlighting",
      ready: () => probe.tokens() !== null,
    });

    await actStep(() => {
      render(
        probe.view([prefix, partial + "tail", "next", ""], true),
        probe.root,
      );
      expect(probe.tokens()).toEqual([
        [{ content: prefix, offset: 0, color }],
        [
          { content: "some", offset: rowOffset, color },
          { content: ending, offset: rowOffset + 4, color },
          { content: "tail", offset: tailOffset },
        ],
        [{ content: "next", offset: tailOffset + 6 }],
        [{ content: "", offset: tailOffset + 12 }],
      ]);
    });
    await actPoll({
      description: "highlighting after the append",
      ready: () => probe.tokens()?.[1]?.[1]?.content === ending + "tail",
    });
  },
);

it("keeps colors when the first row grows but leaves later rows plain", async () => {
  const probe = observeRows();
  roots.render(probe.view(["first", "same"], true), probe.root);
  await actPoll({
    description: "initial highlighting",
    ready: () => probe.tokens() !== null,
  });

  void act(() => {
    render(probe.view(["first!", "same"], true), probe.root);
    expect(probe.tokens()).toEqual([
      [
        { content: "first", offset: 0, color: "#ff0000" },
        { content: "!", offset: 5 },
      ],
      [{ content: "same", offset: 8 }],
    ]);
  });
  await actPoll({
    description: "highlighting for the grown first row",
    ready: () => probe.tokens()?.[0]?.[0]?.content === "first!",
  });
});

it.each([
  { style: "language", lang: "typescript", theme: "dark" },
  { style: "theme", lang: "javascript", theme: "light" },
] as const)(
  "discards existing colors when the $style changes",
  async ({ lang, theme }) => {
    const probe = observeRows();
    const rows = ["first", "second"];
    roots.render(probe.view(rows, true), probe.root);
    await actPoll({
      description: "initial highlighting",
      ready: () => probe.tokens() !== null,
    });

    await actStep(() => {
      render(probe.view(rows, false, lang, theme), probe.root);
      expect(probe.tokens()).toBeNull();
    });
    expect(codeToTokens).toHaveBeenCalledTimes(1);

    await actStep(() => {
      render(probe.view(rows, true, lang, theme), probe.root);
    });
    await actPoll({
      description: "highlighting after opening the gate",
      ready: () => probe.tokens() !== null,
    });
    expect(codeToTokens).toHaveBeenLastCalledWith("first\r\nsecond", {
      lang,
      theme: theme === "light" ? "github-light" : "github-dark",
    });
  },
);

it("keeps the styled prefix aligned with current rows and defers tokenizing while skipped", async () => {
  const root = roots.create();
  function view(rows: string[], gate: boolean, theme: Theme = "dark") {
    return (
      <ThemeContext.Provider value={theme}>
        <HighlightGateContext.Provider value={gate}>
          <CodeRows rows={rows} />
        </HighlightGateContext.Provider>
      </ThemeContext.Provider>
    );
  }
  const spans = () => [...root.querySelectorAll<HTMLSpanElement>("code span")];
  const colors = () => spans().map((span) => span.style.color);

  roots.render(view(["first\r", "changing", "same"], true), root);
  await actPoll({
    description: "initial dark highlighting",
    ready: () => spans().length === 3,
  });
  const first = spans()[0];
  const updated = ["first\r", "changed!", "same", ""];
  await actStep(() => {
    render(view(updated, false), root);
    expect(
      [...root.querySelectorAll("code")].map((row) => row.textContent),
    ).toEqual(updated);
    expect(spans()[0]).toBe(first);
    expect(colors()).toEqual(["rgb(255, 0, 0)", "", "", ""]);
  });
  expect(codeToTokens).toHaveBeenCalledTimes(1);

  await actStep(() => {
    render(view(updated, false, "light"), root);
    expect(colors()).toEqual([]);
  });
  expect(codeToTokens).toHaveBeenCalledTimes(1);

  await actStep(() => {
    render(view(updated, true, "light"), root);
  });
  await actPoll({
    description: "light highlighting after unskip",
    ready: () => colors()[0] === "rgb(0, 0, 255)",
  });
  expect(codeToTokens).toHaveBeenCalledTimes(2);
});
