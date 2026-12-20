import type { ShikiTheme } from "./highlightEngine";
import { createWorkerTokenizer } from "./highlightWorkerClient";

let client: ReturnType<typeof createWorkerTokenizer> | null | undefined;

export function startHighlighter() {
  if (client !== undefined) return;
  try {
    client = createWorkerTokenizer(
      new Worker(new URL("./highlight.worker.ts", import.meta.url), {
        type: "module",
      }),
    );
  } catch (error) {
    client = null;
    console.warn("Shiki: failed to create highlighting worker", error);
  }
}

export function tokenize(
  code: string,
  lang: string,
  theme?: ShikiTheme,
  signal?: AbortSignal,
) {
  startHighlighter();
  return client?.tokenize(code, lang, theme, signal) ?? Promise.resolve(null);
}
