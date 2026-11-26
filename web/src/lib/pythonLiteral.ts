import type { Node } from "web-tree-sitter";
import type { FlowValue } from "./contentFlow";
import { createProjectionAccumulator } from "./sourceTree";

export type PythonLiteral =
  | {
      kind: "text";
      value: FlowValue;
      hasEscape: boolean;
      endsWithContinuation: boolean;
      prefix: "" | "r" | "u";
      quote: "'" | '"' | "'''" | '"""';
    }
  | { kind: "bytes" }
  | { kind: "f-string" }
  | { kind: "undecodable" };

const simpleEscapes = new Map([
  ["\\", "\\"],
  ["'", "'"],
  ['"', '"'],
  ["a", "\x07"],
  ["b", "\b"],
  ["f", "\f"],
  ["n", "\n"],
  ["r", "\r"],
  ["t", "\t"],
  ["v", "\v"],
]);

function decodeEscape(spelling: string): string | null {
  const escape = spelling.slice(1);
  if (escape === "\n" || escape === "\r" || escape === "\r\n") return "";
  const simple = simpleEscapes.get(escape);
  if (simple !== undefined) return simple;
  if (/^[0-7]{1,3}$/.test(escape)) {
    return String.fromCharCode(Number.parseInt(escape, 8));
  }
  if (/^(?:x[\da-fA-F]{2}|u[\da-fA-F]{4}|U[\da-fA-F]{8})$/.test(escape)) {
    const point = Number.parseInt(escape.slice(1), 16);
    return point <= 0x10ffff ? String.fromCodePoint(point) : null;
  }
  if (/^[xuUN]/.test(escape)) return null;
  throw new Error("Unexpected Python escape_sequence");
}

export function pythonLiteralBounds(node: Node): {
  prefix: string;
  quote: Extract<PythonLiteral, { kind: "text" }>["quote"];
  start: number;
  end: number;
} {
  const opening = node.firstNamedChild!;
  const closing = node.lastNamedChild!;
  if (opening.type !== "string_start" || closing.type !== "string_end") {
    throw new Error("Python string lacks delimiters");
  }
  const spelling = opening.text;
  const prefix = spelling.match(/^[a-z]*/i)![0].toLowerCase();
  const quote = spelling.slice(prefix.length);
  if (quote !== "'" && quote !== '"' && quote !== "'''" && quote !== '"""') {
    throw new Error("Unexpected Python quote");
  }
  const start = opening.endIndex;
  // tree-sitter-python 0.25.0 can include raw content in string_end, as in r'\''.
  const end = closing.endIndex - quote.length;
  if (!closing.text.endsWith(quote) || start > end) {
    throw new Error("Invalid Python string bounds");
  }
  return { prefix, quote, start, end };
}

export function decodePythonLiteral(node: Node): PythonLiteral {
  const { prefix, quote, start, end } = pythonLiteralBounds(node);
  if (prefix === "b" || prefix === "br" || prefix === "rb") {
    return { kind: "bytes" };
  }
  if (prefix === "f" || prefix === "fr" || prefix === "rf") {
    return { kind: "f-string" };
  }
  if (prefix !== "" && prefix !== "r" && prefix !== "u") {
    return { kind: "undecodable" };
  }

  const raw = node.text.slice(start - node.startIndex, end - node.startIndex);
  const escapes: Node[] = [];
  for (const part of node.namedChildren.slice(1, -1)) {
    if (part.type !== "string_content")
      throw new Error("Unexpected Python string child");
    for (const escape of part.namedChildren) {
      if (prefix === "r" || escape.type !== "escape_sequence") {
        throw new Error("Unexpected Python string_content child");
      }
      escapes.push(escape);
    }
  }

  const result = createProjectionAccumulator();
  let nextEscape = 0;
  let continuationEnd = -1;
  const hasEscape = prefix !== "r" && raw.includes("\\");
  for (let offset = 0; offset < raw.length; ) {
    const escape = escapes[nextEscape];
    if (escape?.startIndex === start + offset) {
      const decoded = decodeEscape(escape.text);
      if (decoded === null) return { kind: "undecodable" };
      offset = escape.endIndex - start;
      if (decoded === "") continuationEnd = offset;
      result.append(decoded, offset);
      nextEscape++;
      continue;
    }
    const unit = raw.charAt(offset++);
    const next = raw.charAt(offset);
    if (unit === "\\" && prefix !== "r") {
      // The grammar leaves malformed hex escapes and bare CR continuations in the gaps.
      if (/^[xuUN]$/.test(next)) return { kind: "undecodable" };
      if (next === "\r") {
        offset += raw[offset + 1] === "\n" ? 2 : 1;
        continuationEnd = offset;
        continue;
      }
    }
    if (unit === "\r" && next === "\n") offset++;
    result.append(unit === "\r" ? "\n" : unit, offset);
  }
  const value =
    result.length === 0
      ? { text: "", projection: { points: [{ child: 0, parent: 0 }] } }
      : result.finish(raw.length);
  return {
    kind: "text",
    value,
    prefix,
    quote,
    hasEscape,
    endsWithContinuation: continuationEnd === raw.length,
  };
}
