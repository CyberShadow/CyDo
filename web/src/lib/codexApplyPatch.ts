// Adapted from Codex's apply-patch crate at rust-v0.171.0.
// Copyright OpenAI. Licensed under the Apache License, Version 2.0.

import type { PatchChunk } from "./patches";

// Rust str::trim_end uses Unicode White_Space, unlike String.trimEnd().
function trimEnd(text: string): string {
  return text.replace(/\p{White_Space}+$/u, "");
}

// parse_patch_text splits CRLF with str::lines(), then the streaming parser
// strips a trailing CR again from each row terminated by LF.
export function stripNativeRowTerminators(row: string): string {
  return row.replace(/\r{1,2}$/, "");
}

export function parseNativeUpdateChunks(
  sectionText: string,
): PatchChunk[] | null {
  const lines = sectionText.split("\n");
  const chunks: PatchChunk[] = [];
  let i = 1; // The section starts with its *** Update File: directive.
  const firstRow = lines[i];
  if (firstRow !== undefined && trimEnd(firstRow).startsWith("*** Move to: "))
    i++;
  for (; i < lines.length; i++) {
    const row = stripNativeRowTerminators(lines[i]!);
    const directive = trimEnd(row);
    let chunk = chunks.at(-1);
    if (directive === "@@" || directive.startsWith("@@ ")) {
      if (chunk?.lines.length === 0) return null;
      chunks.push({
        context: directive === "@@" ? null : directive.slice(3),
        lines: [],
        endOfFile: false,
      });
      continue;
    }
    if (chunk?.endOfFile) {
      if (directive === "") continue;
      return null;
    }
    if (directive === "*** End of File") {
      if (chunk?.lines.length === 0) return null;
      if (chunk) chunk.endOfFile = true;
      continue;
    }
    if (row !== "" && row[0] !== " " && row[0] !== "-" && row[0] !== "+")
      return null;
    if (!chunk) {
      chunk = { context: null, lines: [], endOfFile: false };
      chunks.push(chunk);
    }
    chunk.lines.push(row === "" ? " " : row);
  }
  return chunks.at(-1)?.lines.length ? chunks : null;
}
