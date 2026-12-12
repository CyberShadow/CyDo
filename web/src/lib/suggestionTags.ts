import type { Html, Nodes, PhrasingContent } from "mdast";
import { inlineTokenSource } from "./markdownParser";

// Suggestion bodies occupy one source line and contain only plain text, code
// spans, emphasis, strong or delete. A pair stays within one phrasing list
// in a paragraph, list item, heading or blockquote. It cannot cross Markdown
// constructs, and links, references, footnotes, tables, HTML and directives
// are outside the contract. Marked's whitespace normalization is permitted.
//
// The source scanner mirrors the one-line contract for copy and extraction.
// It matches equal backtick runs on the same line and skips backtick or tilde
// fences of at least three characters. Whitespace, quote markers and list
// markers may precede an opening fence in any order. A closer has the same
// number of quote markers, any amount of prefix whitespace, and no list
// markers. It uses the same fence character and at least the opening length,
// followed only by whitespace. Indented code, multiline spans, and agreement
// on malformed input are outside the contract.
const opener = "<suggestion>";
const closer = "</suggestion>";

function allowed(node: PhrasingContent): boolean {
  switch (node.type) {
    case "text":
    case "inlineCode":
      return true;
    case "emphasis":
    case "strong":
    case "delete":
      return node.children.every(allowed);
    default:
      return false;
  }
}

function suggestionBody(nodes: readonly PhrasingContent[]): string | undefined {
  let body = "";
  for (const node of nodes) {
    const raw = inlineTokenSource(node);
    if (raw === undefined || /[\r\n]/.test(raw) || !allowed(node))
      return undefined;
    body += raw;
  }
  return body.trim() ? body : undefined;
}

interface SuggestionDecisions {
  pairs: Map<Html, { body: string; labelLength: number }>;
  pending: Set<Html>;
}

const blockDecisions = new WeakMap<Nodes, SuggestionDecisions>();

export function suggestionsForBlock(root: Nodes): SuggestionDecisions {
  const cached = blockDecisions.get(root);
  if (cached) return cached;
  const pairs: SuggestionDecisions["pairs"] = new Map();
  const pending = new Set<Html>();
  const decisions = { pairs, pending };
  blockDecisions.set(root, decisions);

  function visit(node: Nodes, trailing: boolean) {
    switch (node.type) {
      case "paragraph":
      case "heading":
        scan(node.children);
        break;
      case "blockquote":
      case "list":
      case "listItem":
        node.children.forEach((child, index) => {
          visit(child, trailing && index === node.children.length - 1);
        });
        break;
      case "html":
        // Marked emits a bare opener as block HTML until more prose arrives.
        if (trailing && node.value.trim() === opener) pending.add(node);
        break;
    }
  }

  function scan(nodes: readonly PhrasingContent[]) {
    let opening: { node: Html; index: number } | undefined;
    for (const [index, node] of nodes.entries()) {
      if (node.type === "html" && node.value === opener) {
        opening = { node, index };
      } else if (node.type === "html" && node.value === closer && opening) {
        const label = nodes.slice(opening.index + 1, index);
        const body = suggestionBody(label);
        if (body !== undefined)
          pairs.set(opening.node, { body, labelLength: label.length });
        opening = undefined;
      }
      switch (node.type) {
        case "emphasis":
        case "strong":
        case "delete":
          scan(node.children);
          break;
      }
    }
    if (opening) pending.add(opening.node);
  }

  visit(root, true);
  return decisions;
}

function escaped(line: string, index: number): boolean {
  let start = index;
  while (line[start - 1] === "\\") start--;
  return (index - start) % 2 !== 0;
}

function* scanLine(line: string) {
  const tokens = [...line.matchAll(/`+|<\/?suggestion>/g)];
  const nextRun = new Map<number, number>();
  const codeEnds = new Map<number, number>();
  for (let i = tokens.length - 1; i >= 0; i--) {
    const { 0: value, index } = tokens[i]!;
    if (value[0] !== "`") continue;
    const end = nextRun.get(value.length - Number(escaped(line, index)));
    if (end !== undefined) codeEnds.set(i, end);
    nextRun.set(value.length, i);
  }

  let start: number | undefined;
  for (let i = 0; i < tokens.length; i++) {
    const { 0: value, index } = tokens[i]!;
    if (value[0] === "`") {
      i = codeEnds.get(i) ?? i;
    } else if (escaped(line, index)) {
      continue;
    } else if (value === opener) {
      start = index;
    } else if (start !== undefined) {
      const body = line.slice(start + opener.length, index);
      if (body.trim()) yield { start, close: index, body };
      start = undefined;
    }
  }
}

function* scanSuggestions(markdown: string) {
  if (!markdown.includes(opener)) return;
  let fence: { run: string; quoteCount: number } | undefined;
  const prefix = /[ \t]+|>|(?:[-+*]|[0-9]{1,9}[.)])(?=[ \t])/y;
  const fenceMarker = /(`{3,}|~{3,})([^\r\n]*)/y;
  for (const { 0: line, index } of markdown.matchAll(/[^\r\n]+/g)) {
    // Consume each prefix token once so nested lists cannot make fence
    // detection backtrack over different ways to split the whitespace.
    prefix.lastIndex = 0;
    let start = 0;
    let quoteCount = 0;
    let hasListMarker = false;
    for (let token = prefix.exec(line); token; token = prefix.exec(line)) {
      start = prefix.lastIndex;
      const first = token[0][0];
      if (first === ">") quoteCount++;
      else if (first !== " " && first !== "\t") hasListMarker = true;
    }
    fenceMarker.lastIndex = start;
    const marker = fenceMarker.exec(line);
    if (fence !== undefined) {
      if (
        marker &&
        marker[1]![0] === fence.run[0] &&
        marker[1]!.length >= fence.run.length &&
        quoteCount === fence.quoteCount &&
        !hasListMarker &&
        /^[ \t]*$/.test(marker[2]!)
      )
        fence = undefined;
    } else if (marker && (marker[1]![0] === "~" || !marker[2]!.includes("`"))) {
      fence = { run: marker[1]!, quoteCount };
    } else if (line.includes(opener)) {
      for (const { start, close, body } of scanLine(line))
        yield {
          start: index + start,
          end: index + close + closer.length,
          body,
        };
    }
  }
}

export function stripSuggestionTags(markdown: string): string {
  let stripped = "";
  let offset = 0;
  for (const { start, end, body } of scanSuggestions(markdown)) {
    stripped += markdown.slice(offset, start) + body;
    offset = end;
  }
  return stripped + markdown.slice(offset);
}

export function extractSuggestionTags(markdown: string): string[] {
  return Array.from(scanSuggestions(markdown), ({ body }) => body);
}
