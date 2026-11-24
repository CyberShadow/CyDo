import type { CydoMeta } from "./types";

export function selectSystemUserMessageDisplay(meta: CydoMeta) {
  const vars = meta.vars ?? {};
  const entries = Object.entries(vars);
  if (entries.length === 0) return null;

  const bodyText = meta.bodyVar ? vars[meta.bodyVar] : undefined;
  return {
    body:
      bodyText === undefined
        ? undefined
        : { text: bodyText, markdown: meta.bodyMarkdown ?? false },
    otherVars: entries.filter(([key]) => key !== meta.bodyVar),
  };
}
