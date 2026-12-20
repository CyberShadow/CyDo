import {
  createHighlighter,
  type BundledLanguage,
  type Highlighter,
  type ThemedToken,
} from "shiki";
import jqGrammar from "./vendor/jq-grammar/jq.tmLanguage.json";

export type ShikiTheme = "github-dark" | "github-light";

let highlighterPromise: Promise<Highlighter> | null = null;

function getHighlighter(): Promise<Highlighter> {
  if (!highlighterPromise) {
    highlighterPromise = createHighlighter({
      themes: ["github-dark", "github-light"],
      langs: [],
    });
  }
  return highlighterPromise;
}

export function startInProcess() {
  // Tokenization reports initialization failures when a request needs the engine.
  void getHighlighter().catch(() => {});
}

const customLanguages: Readonly<Record<string, typeof jqGrammar>> = {
  jq: jqGrammar,
};

const loadedLangs = new Set<string>();

export async function tokenizeInProcess(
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
