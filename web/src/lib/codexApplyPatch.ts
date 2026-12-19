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

function trim(text: string): string {
  return trimEnd(text).replace(/^\p{White_Space}+/u, "");
}

function normalizePunctuation(text: string): string {
  return trim(text)
    .replace(/[\u2010-\u2015\u2212]/g, "-")
    .replace(/[\u2018-\u201B]/g, "'")
    .replace(/[\u201C-\u201F]/g, '"')
    .replace(/[\u00A0\u2002-\u200A\u202F\u205F\u3000]/g, " ");
}

function seekSequence(
  lines: string[],
  pattern: string[],
  start: number,
  eof: boolean,
): { index: number; exact: boolean } | null {
  if (pattern.length === 0) return { index: start, exact: true };
  const last = lines.length - pattern.length;
  const first = eof ? Math.max(last, start) : start;
  for (const normalize of [null, trimEnd, trim, normalizePunctuation]) {
    const expected = normalize ? pattern.map(normalize) : pattern;
    for (let index = first; index <= last; index++) {
      if (
        expected.every((line, offset) => {
          const candidate = lines[index + offset]!;
          return line === (normalize ? normalize(candidate) : candidate);
        })
      ) {
        return { index, exact: normalize === null };
      }
    }
  }
  return null;
}

export function applyNativeChunks(
  before: string,
  chunks: PatchChunk[],
): string | null {
  const source = Array.from(before.matchAll(/([^\r\n]*)(\r\n|\r|\n|$)/g))
    .filter(([row]) => row !== "")
    .map(([, text, ending]) => ({ text: text!, ending: ending! }));
  const preferredEnding =
    source.find(({ ending }) => ending !== "")?.ending ?? "\n";
  const original = source.map(({ text }) => text);
  const replacements: { index: number; count: number; added: string[] }[] = [];
  let lineIndex = 0;

  for (const chunk of chunks) {
    if (chunk.context !== null) {
      const match = seekSequence(original, [chunk.context], lineIndex, false);
      if (!match?.exact) return null;
      lineIndex = match.index + 1;
    }

    const oldLines: string[] = [];
    const newLines: string[] = [];
    const context: [number, number][] = [];
    for (const row of chunk.lines) {
      const prefix = row[0];
      if (prefix === " ") context.push([oldLines.length, newLines.length]);
      const text = row.slice(1);
      if (prefix !== "+") oldLines.push(text);
      if (prefix !== "-") newLines.push(text);
    }
    if (oldLines.length === 0) {
      replacements.push({ index: original.length, count: 0, added: newLines });
      continue;
    }

    let match = seekSequence(original, oldLines, lineIndex, chunk.endOfFile);
    if (!match && oldLines.at(-1) === "") {
      oldLines.pop();
      if (newLines.at(-1) === "") newLines.pop();
      match = seekSequence(original, oldLines, lineIndex, chunk.endOfFile);
    }
    if (!match?.exact) return null;
    const { index } = match;

    // Leave matched context rows in the source so they retain their endings.
    let oldStart = 0;
    let newStart = 0;
    for (const [oldContext, newContext] of [
      ...context.filter(
        ([old, next]) => old < oldLines.length && next < newLines.length,
      ),
      [oldLines.length, newLines.length] as const,
    ]) {
      if (oldStart !== oldContext || newStart !== newContext) {
        replacements.push({
          index: index + oldStart,
          count: oldContext - oldStart,
          added: newLines.slice(newStart, newContext),
        });
      }
      oldStart = oldContext + 1;
      newStart = newContext + 1;
    }
    lineIndex = index + oldLines.length;
  }

  replacements.sort((a, b) => a.index - b.index);
  const result: string[] = [];
  let sourceIndex = 0;
  for (const { index, count, added } of replacements) {
    for (; sourceIndex < index; sourceIndex++) {
      const { text, ending } = source[sourceIndex]!;
      result.push(text + (ending || preferredEnding));
    }
    sourceIndex += count;
    for (const line of added) result.push(line + preferredEnding);
  }
  for (; sourceIndex < source.length; sourceIndex++) {
    const { text, ending } = source[sourceIndex]!;
    result.push(text + (ending || preferredEnding));
  }
  return result.join("");
}
