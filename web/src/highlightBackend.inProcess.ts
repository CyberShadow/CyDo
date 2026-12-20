import { tokenizeInProcess, type ShikiTheme } from "./highlightEngine";

export { startInProcess as startHighlighter } from "./highlightEngine";

export async function tokenize(
  code: string,
  lang: string,
  theme?: ShikiTheme,
  signal?: AbortSignal,
) {
  signal?.throwIfAborted();
  return tokenizeInProcess(code, lang, theme);
}
