import { vi } from "vitest";

const languageLoadObservers = new Set<(language: string) => void>();

export function observeShikiLanguageLoads(
  observer: (language: string) => void,
) {
  languageLoadObservers.add(observer);
  return () => {
    languageLoadObservers.delete(observer);
  };
}

// Unit tests run real tokenization without Shiki's 500 ms wall-clock cutoff per line.
vi.mock(import("shiki"), async (importOriginal) => {
  const shiki = await importOriginal();
  const createHighlighter: typeof shiki.createHighlighter = async (options) => {
    const highlighter = await shiki.createHighlighter(options);
    return {
      ...highlighter,
      loadLanguage: (...languages) => {
        for (const language of languages) {
          if (typeof language === "string") {
            for (const observe of languageLoadObservers) observe(language);
          }
        }
        return highlighter.loadLanguage(...languages);
      },
      codeToTokens: (code, options) =>
        highlighter.codeToTokens(code, { ...options, tokenizeTimeLimit: 0 }),
    };
  };
  return { ...shiki, createHighlighter };
});
