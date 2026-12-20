/** @vitest-environment jsdom */

import { h, render } from "preact";
import { act } from "preact/test-utils";
import { afterEach, describe, expect, it, vi } from "vitest";
import { actPoll, actStep } from "./test-support/preactAct";

const shiki = vi.hoisted(() => ({
  createHighlighter: vi.fn(),
}));

vi.mock("shiki", () => ({
  createHighlighter: shiki.createHighlighter,
}));

type Deferred<Value> = {
  promise: Promise<Value>;
  resolve: (value: Value) => void;
};

function deferred<Value>(): Deferred<Value> {
  let resolve: (value: Value) => void;
  const promise = new Promise<Value>((resolvePromise) => {
    resolve = resolvePromise;
  });
  return { promise, resolve: resolve! };
}

function tokenLines(code: string) {
  return [[{ content: code }]];
}

async function importHighlight() {
  vi.resetModules();
  return import("./highlight");
}

afterEach(() => {
  shiki.createHighlighter.mockReset();
  vi.restoreAllMocks();
});

describe("useHighlight", () => {
  it("does not let a superseded completion replace newer tokens", async () => {
    const shownLanguage = deferred<undefined>();
    const oldLanguage = deferred<undefined>();
    const newLanguage = deferred<undefined>();
    const highlighter = {
      loadLanguage: vi.fn((language: string) => {
        if (language === "shown") return shownLanguage.promise;
        if (language === "old") return oldLanguage.promise;
        if (language === "new") return newLanguage.promise;
        throw new Error(`unexpected language ${language}`);
      }),
      codeToTokens: vi.fn((code: string) => ({ tokens: tokenLines(code) })),
    };
    shiki.createHighlighter.mockResolvedValueOnce(highlighter);
    const { useHighlight } = await importHighlight();
    const container = document.createElement("div");
    document.body.appendChild(container);
    let tokens: ReturnType<typeof useHighlight>["tokens"] = null;

    function Probe({ code, lang }: { code: string; lang: string }) {
      tokens = useHighlight(code, lang).tokens;
      return null;
    }

    try {
      await act(() => {
        render(h(Probe, { code: "shown code", lang: "shown" }), container);
      });
      await actPoll({
        description: "shown language load to start",
        ready: () =>
          highlighter.loadLanguage.mock.calls.some(
            ([lang]) => lang === "shown",
          ),
      });

      await act(() => {
        shownLanguage.resolve(undefined);
      });
      await actPoll({
        description: "shown code tokens to render",
        ready: () => tokens !== null,
      });
      expect(tokens).toEqual(tokenLines("shown code"));

      await act(() => {
        render(h(Probe, { code: "old code", lang: "old" }), container);
      });
      await actPoll({
        description: "old language load to start",
        ready: () =>
          highlighter.loadLanguage.mock.calls.some(([lang]) => lang === "old"),
      });
      expect(tokens).toBeNull();

      await act(() => {
        render(h(Probe, { code: "new code", lang: "new" }), container);
      });
      await actPoll({
        description: "new language load to start",
        ready: () =>
          highlighter.loadLanguage.mock.calls.some(([lang]) => lang === "new"),
      });

      await act(() => {
        newLanguage.resolve(undefined);
      });
      await actPoll({
        description: "new code tokens to render",
        ready: () => tokens !== null,
      });
      expect(tokens).toEqual(tokenLines("new code"));

      await act(async () => {
        oldLanguage.resolve(undefined);
        await oldLanguage.promise;
      });
      // This non-flaky negative check has no completion signal for cancelled work.
      await actStep();
      expect(tokens).toEqual(tokenLines("new code"));
    } finally {
      await act(() => {
        render(null, container);
      });
      container.remove();
    }
  });

  it.each(["gate close", "unmount", "code change"])(
    "aborts pending highlighting on %s without another render",
    async (change) => {
      const { useHighlight, HighlightGateContext } = await importHighlight();
      const backend = await import("./highlightBackend");
      const tokenize = vi.spyOn(backend, "tokenize").mockImplementation(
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
      const container = document.createElement("div");
      document.body.appendChild(container);
      const renders: Array<ReturnType<typeof useHighlight>> = [];

      function Probe({ code }: { code: string }) {
        renders.push(useHighlight(code, "typescript"));
        return null;
      }

      function view(code: string, gate = true) {
        return h(
          HighlightGateContext.Provider,
          { value: gate },
          h(Probe, { code }),
        );
      }

      try {
        await act(() => {
          render(view("let x = 1;"), container);
        });
        expect(tokenize).toHaveBeenCalledTimes(1);
        const signal = tokenize.mock.calls[0]![3]!;
        expect(signal.aborted).toBe(false);

        const expectedRenderCount =
          renders.length + (change === "unmount" ? 0 : 1);
        await act(() => {
          render(
            change === "unmount"
              ? null
              : view(
                  change === "code change" ? "let x = 2;" : "let x = 1;",
                  change !== "gate close",
                ),
            container,
          );
        });
        expect(signal.aborted).toBe(true);
        await actStep();
        expect(renders).toHaveLength(expectedRenderCount);
        expect(renders.at(-1)).toEqual({ tokens: null, pending: true });
      } finally {
        await act(() => {
          render(null, container);
        });
        container.remove();
      }
    },
  );

  it("does not render a completion after unmount", async () => {
    const language = deferred<undefined>();
    const highlighter = {
      loadLanguage: vi.fn(() => language.promise),
      codeToTokens: vi.fn((code: string) => ({ tokens: tokenLines(code) })),
    };
    shiki.createHighlighter.mockResolvedValueOnce(highlighter);
    const { useHighlight } = await importHighlight();
    const container = document.createElement("div");
    document.body.appendChild(container);
    const renders: Array<ReturnType<typeof useHighlight>["tokens"]> = [];

    function Probe() {
      const tokens = useHighlight("unmounted code", "typescript").tokens;
      renders.push(tokens);
      return null;
    }

    try {
      await act(() => {
        render(h(Probe, {}), container);
      });
      await actPoll({
        description: "TypeScript language load to start",
        ready: () => highlighter.loadLanguage.mock.calls.length > 0,
      });
      expect(highlighter.loadLanguage).toHaveBeenCalledWith("typescript");

      await act(() => {
        render(null, container);
      });
      const renderCountAtUnmount = renders.length;

      await act(async () => {
        language.resolve(undefined);
        await language.promise;
      });
      // This non-flaky negative check has no completion signal for cancelled work.
      await actStep();
      expect(renders).toHaveLength(renderCountAtUnmount);
    } finally {
      await act(() => {
        render(null, container);
      });
      container.remove();
    }
  });
});

it("tokenizes jq and awk with Shiki", async () => {
  vi.doUnmock("shiki");
  await import("./test-support/shikiFullTokenization");
  const { tokenize } = await importHighlight();

  for (const [source, language] of [
    [".a | select(.b)", "jq"],
    ["{ print $1 }", "awk"],
  ] as const) {
    const tokens = (await tokenize(source, language))?.flat() ?? [];
    expect(tokens.map((token) => token.content).join("")).toBe(source);
    expect(new Set(tokens.map((token) => token.color)).size).toBeGreaterThan(1);
  }
});
