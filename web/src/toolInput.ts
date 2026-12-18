import {
  cydoAskQuestionKey,
  nativeAskQuestionKey,
  toolIs,
} from "./toolIdentity";
import type { Block } from "./types";

export function toolInput(block: Block): Record<string, unknown> {
  const input = block.input as Record<string, unknown> | null | undefined;
  if (input != null) return input;
  if (block.completed) return {};
  const requireClosedObjects = toolIs(
    block.name ?? "",
    block.driver,
    block.toolServer,
    cydoAskQuestionKey,
    nativeAskQuestionKey,
  );
  return tryParsePartialJson(block.text, requireClosedObjects);
}

export function blockToolCall(block: Block) {
  return {
    name: block.name ?? "",
    toolServer: block.toolServer,
    driver: block.driver,
    input: toolInput(block),
    ask:
      block.ask || block.input != null
        ? {
            questions: block.ask?.questions,
            answers:
              block.completed && !block.denial ? block.ask?.answers : undefined,
            comment:
              block.completed && !block.denial ? block.ask?.comment : undefined,
          }
        : undefined,
    result: block.completed ? block.result : undefined,
    streaming: !block.completed,
  };
}

/** Best-effort parse of an incomplete JSON string by closing open delimiters.
 *
 * Returns a valid object for any non-empty input (never null). When the input
 * ends mid-value, falls back to the last structurally complete position. */
function tryParsePartialJson(
  partial: string,
  requireClosedObjects: boolean,
): Record<string, unknown> {
  if (!partial) return {};
  try {
    return JSON.parse(partial) as Record<string, unknown>;
  } catch {}

  let s = partial;

  // Phase 1: Close any open string.
  // If the string ends with an odd number of backslashes, complete the
  // dangling escape sequence so the closing quote isn't consumed by it.
  let inString = false;
  let stringStart = -1;
  for (let i = 0; i < s.length; i++) {
    if (s[i] === "\\" && inString) {
      i++;
      continue;
    }
    if (s[i] === '"') {
      inString = !inString;
      if (inString) stringStart = i;
    }
  }
  if (inString && stringStart === s.length - 1) {
    // The string has just started. Let the boundary fallback drop its field.
    s = s.slice(0, -1);
  } else if (inString) {
    let trailingBs = 0;
    for (let j = s.length - 1; j >= 0; j--) {
      if (s[j] === "\\") trailingBs++;
      else break;
    }
    if (trailingBs % 2 === 1) s += "\\";
    s += '"';
  }

  // Phase 2: Walk through tracking brackets and recording "clean boundary"
  // snapshots — positions where truncating + closing brackets yields valid JSON.
  const snapshots: Array<{ pos: number; stack: string[] }> = [];
  const stack: string[] = [];
  inString = false;
  for (let i = 0; i < s.length; i++) {
    if (s[i] === "\\" && inString) {
      i++;
      continue;
    }
    if (s[i] === '"') {
      inString = !inString;
      continue;
    }
    if (inString) continue;
    if (s[i] === "{" || s[i] === "[") {
      stack.push(s[i] === "{" ? "}" : "]");
      snapshots.push({ pos: i + 1, stack: [...stack] });
    } else if (s[i] === "}" || s[i] === "]") {
      stack.pop();
      snapshots.push({ pos: i + 1, stack: [...stack] });
    } else if (s[i] === ",") {
      snapshots.push({ pos: i, stack: [...stack] });
    }
  }

  // Phase 3: Try parsing with computed closers, then fall back to snapshots.
  snapshots.push({ pos: s.length, stack });
  for (let i = snapshots.length - 1; i >= 0; i--) {
    const snap = snapshots[i]!;
    // Keep an AskUserQuestion question hidden until its object is complete.
    // The outer input object and questions array may remain open.
    if (requireClosedObjects && snap.stack.includes("}", 1)) continue;
    const c = [...snap.stack].reverse().join("");
    try {
      return JSON.parse(s.slice(0, snap.pos) + c) as Record<string, unknown>;
    } catch {}
  }

  return {};
}
