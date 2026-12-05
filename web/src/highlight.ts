import {
  createHighlighter,
  type ThemedToken,
  type BundledLanguage,
} from "shiki";
import type { Highlighter } from "shiki";
import { getTokenStyleObject } from "@shikijs/core";
import { createContext, h, Fragment } from "preact";
import { useContext, useState, useEffect } from "preact/hooks";
import jqGrammar from "./vendor/jq-grammar/jq.tmLanguage.json";
import { langFromPath } from "./highlightLanguages.mjs";
import { useCurrentTheme } from "./useTheme";
import { splitOutputRows } from "./lib/outputPlan";

export type { ThemedToken };

export const HighlightGateContext = createContext(true);

let highlighterPromise: Promise<Highlighter> | null = null;

export { langFromPath };

export type ShikiTheme = "github-dark" | "github-light";

function getHighlighter(): Promise<Highlighter> {
  if (!highlighterPromise) {
    highlighterPromise = createHighlighter({
      themes: ["github-dark", "github-light"],
      langs: [],
    });
  }
  return highlighterPromise;
}

const customLanguages: Readonly<Record<string, typeof jqGrammar>> = {
  jq: jqGrammar,
};

const loadedLangs = new Set<string>();

export async function tokenize(
  code: string,
  lang: string,
  theme: ShikiTheme = "github-dark",
): Promise<ThemedToken[][] | null> {
  let hl: Highlighter;
  try {
    hl = await getHighlighter();
  } catch (error) {
    console.warn("Shiki: failed to create highlighter", error);
    return null;
  }
  if (!loadedLangs.has(lang)) {
    try {
      await hl.loadLanguage(
        (Object.hasOwn(customLanguages, lang)
          ? customLanguages[lang]
          : lang) as Parameters<Highlighter["loadLanguage"]>[0],
      );
      loadedLangs.add(lang);
    } catch (e) {
      console.warn(`Shiki: failed to load language "${lang}"`, e);
      return null;
    }
  }
  const result = hl.codeToTokens(code, {
    lang: lang as BundledLanguage,
    theme,
  });
  return result.tokens;
}

export interface Highlight {
  tokens: ThemedToken[][] | null;
  pending: boolean;
}

export function highlightClass(pending: boolean, base = ""): string {
  return pending ? (base ? `${base} syntax-code` : "syntax-code") : base;
}

export function useHighlight(
  code: string | null | undefined,
  lang: string | null | undefined,
): Highlight {
  const gate = useContext(HighlightGateContext);
  const appTheme = useCurrentTheme();
  const shikiTheme: ShikiTheme =
    appTheme === "light" ? "github-light" : "github-dark";
  const [highlighted, setHighlighted] = useState<{
    code: string;
    lang: string;
    theme: ShikiTheme;
    tokens: ThemedToken[][] | null;
  } | null>(null);

  const sameStyle =
    highlighted !== null &&
    highlighted.lang === lang &&
    highlighted.theme === shikiTheme;
  const matches = sameStyle && highlighted.code === code;

  useEffect(() => {
    if (!gate || !code || !lang || matches) return;
    let cancelled = false;
    void tokenize(code, lang, shikiTheme).then((tokens) => {
      if (!cancelled) setHighlighted({ code, lang, theme: shikiTheme, tokens });
    });
    return () => {
      cancelled = true;
    };
  }, [code, lang, shikiTheme, gate, matches]);

  if (matches) return { tokens: highlighted.tokens, pending: false };
  return {
    tokens:
      code && sameStyle && highlighted.tokens
        ? provisionalTokens(code, highlighted.tokens)
        : null,
    pending: Boolean(code && lang),
  };
}

export function provisionalTokens(
  code: string,
  previous: ThemedToken[][],
  includePlain = true,
): ThemedToken[][] | null {
  let canReuse = true;
  let reusedRows = 0;
  let offset = 0;
  const tokens = sourceRows(code).map(({ text, terminator }, index) => {
    const row = previous[index];
    const rowOffset = offset;
    offset += text.length + terminator.length;
    // A changed row can change the grammar state of every row after it.
    if (canReuse && row && (row.length === 0 || row[0]!.offset === rowOffset)) {
      const previousText = row.map((token) => token.content).join("");
      if (previousText === text) {
        reusedRows++;
        return row;
      }
      if (previousText && text.startsWith(previousText)) {
        canReuse = false;
        reusedRows++;
        if (!includePlain) return row;
        return [
          ...row,
          {
            content: text.slice(previousText.length),
            offset: rowOffset + previousText.length,
          },
        ];
      }
    }
    canReuse = false;
    return includePlain ? [{ content: text, offset: rowOffset }] : [];
  });
  return reusedRows > 0 ? tokens : null;
}

export function tokenStyle({
  color,
  fontStyle,
}: Pick<ThemedToken, "color" | "fontStyle">) {
  return getTokenStyleObject({ color, fontStyle });
}

export function renderTokens(tokens: ThemedToken[]): h.JSX.Element {
  return h(
    Fragment,
    null,
    tokens.map((t, i) =>
      h("span", { key: i, style: tokenStyle(t) }, t.content),
    ),
  );
}

export function highlightRowAt(
  tokens: ThemedToken[][] | null,
  index: number,
  source: string,
): ThemedToken[] | null {
  if (!tokens) return null;
  const row = tokens[index];
  if (!row || row.map((token) => token.content).join("") !== source) {
    throw new Error("Highlight token rows do not match source rows");
  }
  return row;
}

export function renderHighlightedRow(
  tokens: ThemedToken[][] | null,
  index: number,
  source: string,
): h.JSX.Element | string {
  const row = highlightRowAt(tokens, index, source);
  return row ? renderTokens(row) : source;
}

function assertHighlightRowCount(
  rowCount: number,
  tokens: ThemedToken[][],
): void {
  if (rowCount !== tokens.length) {
    throw new Error("Highlight token rows do not match source rows");
  }
}

export function useHighlightRows(
  rows: readonly string[],
  lang: string | null,
): Highlight {
  // This buffer is for tokenization only. CRLF keeps a payload CR intact.
  const highlight = useHighlight(rows.join("\r\n"), lang);
  if (highlight.tokens) assertHighlightRowCount(rows.length, highlight.tokens);
  return highlight;
}

function sourceRows(source: string) {
  const rows = Array.from(splitOutputRows(source));
  // Shiki includes an empty last row for empty or newline-terminated source.
  if (source === "" || source.endsWith("\n")) {
    rows.push({ text: "", terminator: "" });
  }
  return rows;
}

export function highlightedSourceRows(source: string, tokens: ThemedToken[][]) {
  const rows = sourceRows(source);
  assertHighlightRowCount(rows.length, tokens);
  rows.forEach(({ text }, index) => highlightRowAt(tokens, index, text));
  return rows;
}

export function renderHighlightedSource(
  source: string,
  tokens: ThemedToken[][] | null,
): h.JSX.Element | string {
  if (!tokens) return source;

  const rows = highlightedSourceRows(source, tokens);

  return h(
    Fragment,
    null,
    rows.map(({ terminator }, index) =>
      h(Fragment, { key: index }, renderTokens(tokens[index]!), terminator),
    ),
  );
}
