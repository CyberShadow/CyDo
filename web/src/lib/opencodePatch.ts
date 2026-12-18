/* Parse-only port of OpenCode v2.5.1 packages/util/src/patch.ts.

MIT License

Copyright (c) 2025 opencode

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
*/

import type { NormalizedFileChange } from "./fileChanges";

const eofMarker = "*** End of File";
const movePrefix = "*** Move to:";
const endMarker = "*** End Patch";
const environmentPrefix = "*** Environment ID:";
const headers = [
  { prefix: "*** Add File: ", op: "add", label: "Add" },
  { prefix: "*** Delete File: ", op: "delete", label: "Delete" },
  { prefix: "*** Update File: ", op: "update", label: "Patch" },
] as const;

function isBoundary(line: string): boolean {
  return (
    line === endMarker || headers.some(({ prefix }) => line.startsWith(prefix))
  );
}

function parseUpdate(lines: readonly string[], index: number, end: number) {
  let chunk: "empty" | "populated" | undefined;
  let afterEof = false;
  for (; index < end; index++) {
    const line = lines[index]!;
    const marker = line.trimEnd();
    const startsChunk = marker === "@@" || marker.startsWith("@@ ");
    if (afterEof) {
      if (marker === "") continue;
      if (startsChunk) afterEof = false;
      else if (isBoundary(marker)) break;
      else return null;
    }
    if (marker === eofMarker) {
      if (chunk === "empty") return null;
      afterEof = chunk === "populated";
      continue;
    }
    if (isBoundary(marker)) break;
    if (startsChunk) {
      if (chunk === "empty") return null;
      chunk = "empty";
      continue;
    }
    if (line !== "" && !/^[ +-]/.test(line)) return null;
    chunk = "populated";
  }
  return chunk === "populated" ? index : null;
}

/** Decode the requested operations for display without inferring file content or hunk offsets. */
export function parseOpencodePatch(input: string): NormalizedFileChange[] {
  const trimmed = input.trim();
  const patch =
    trimmed.match(/^(?:cat\s+)?<<(['"]?)(\w+)\1\s*\n([\s\S]*?)\n\2\s*$/)?.[3] ??
    trimmed;
  const lines = patch
    .split("\n")
    .map((line) => (line.endsWith("\r") ? line.slice(0, -1) : line));
  const end = lines.length - 1;
  if (
    end < 1 ||
    lines[0]?.trim() !== "*** Begin Patch" ||
    lines[end]?.trim() !== endMarker
  )
    return [];

  const changes: NormalizedFileChange[] = [];
  let index = 1;
  while (index < end) {
    const start = index++;
    const header = lines[start]!.trim();
    if (
      start === 1 &&
      header.startsWith(environmentPrefix) &&
      header.slice(environmentPrefix.length).trim()
    )
      continue;

    const operation = headers.find(({ prefix }) => header.startsWith(prefix));
    if (!operation) return [];
    const { prefix, op } = operation;
    let path = header.slice(prefix.length).trim();
    let label: string = operation.label;

    if (op === "add") {
      while (index < end && !isBoundary(lines[index]!.trim())) {
        if (!lines[index]!.startsWith("+")) return [];
        index++;
      }
    } else if (op === "delete") {
      if (index < end && !isBoundary(lines[index]!.trim())) return [];
    } else {
      while (lines[index]?.trimEnd() === eofMarker) index++;
      const move = lines[index]?.trimEnd();
      if (move === movePrefix || move?.startsWith(movePrefix + " ")) {
        path = move.slice(movePrefix.length + 1).trim();
        if (!path) return [];
        label = "Move";
        index++;
      }
      const next = parseUpdate(lines, index, end);
      if (next === null) return [];
      index = next;
    }

    const patchText = lines.slice(start, index).join("\n");
    changes.push({
      path,
      op,
      label,
      patchText,
      patchHasBody: true,
      raw: patchText,
    });
  }
  return changes;
}
