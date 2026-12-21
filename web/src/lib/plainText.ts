import { createIncremarkParser } from "@incremark/core";
import { decodeString } from "micromark-util-decode-string";
import type { Definition, Nodes, RootContent } from "mdast";
import {
  CydoMarkedAstBuilder,
  collectDefinitions,
  decodeCharacterReferences,
  imageAltParts,
  referenceKey,
  referenceSuffix,
} from "./markdownParser";
import { isPhrasingNode } from "./rawHtml";
import { stripSuggestionTags } from "./suggestionTags";

function textContent(
  node: Nodes,
  definitions: ReadonlyMap<string, Definition>,
  insideLink = false,
  flow = true,
): string {
  const phrasing = (nodes: Nodes[], inLink = insideLink) =>
    nodes
      .map((child) => textContent(child, definitions, inLink, false))
      .join("");
  const blocks = (nodes: RootContent[]) =>
    nodes
      .map((child) =>
        isPhrasingNode(child)
          ? textContent(child, definitions, insideLink, false)
          : ` ${textContent(child, definitions, insideLink)} `,
      )
      .join("");

  switch (node.type) {
    case "text":
      return decodeCharacterReferences(node.value);
    case "code":
    case "inlineCode":
    case "html":
      return node.value;
    case "image":
      return imageAltParts(decodeString(node.alt ?? "")).join("");
    case "imageReference": {
      const alt = decodeString(node.alt ?? "");
      return definitions.has(referenceKey(node))
        ? imageAltParts(alt).join("")
        : `![${alt}]${referenceSuffix(node)}`;
    }
    case "link":
      return phrasing(node.children, true);
    case "linkReference":
      return !insideLink && definitions.has(referenceKey(node))
        ? phrasing(node.children, true)
        : `[${phrasing(node.children)}]${referenceSuffix(node)}`;
    case "footnoteReference":
      return `[^${node.label ?? node.identifier}]`;
    case "footnoteDefinition":
      return `[^${node.label ?? node.identifier}]: ${blocks(node.children)}`;
    case "break":
      return " ";
    case "heading":
    case "paragraph":
    case "tableCell":
      return phrasing(node.children);
    case "table":
    case "tableRow":
      return node.children
        .map((child) => textContent(child, definitions))
        .join(" ");
    default:
      if (!("children" in node)) return "";
      // The renderer uses FlowChildren for block containers, including
      // directives, and InlineChildren for phrasing containers.
      return flow ? blocks(node.children) : phrasing(node.children);
  }
}

/**
 * CommonMark end-of-input semantics applied to the cut prefix. Unclosed
 * emphasis stays literal. An open fence loses its fence line and keeps its
 * body. An open HTML comment shows literally, as raw HTML does in chat (A23).
 */
export function plainText(markdown: string): string {
  if (!markdown.trim()) return "";
  const parser = createIncremarkParser({
    gfm: true,
    breaks: true,
    astBuilder: CydoMarkedAstBuilder,
  } as Parameters<typeof createIncremarkParser>[0]);
  const source = stripSuggestionTags(markdown.replace(/\r\n?/g, "\n"));
  const { ast } = parser.append(source);
  const definitions = new Map<string, Definition>();
  for (const node of ast.children) collectDefinitions(node, definitions);
  return singleLinePreview(textContent(ast, definitions));
}

export function singleLinePreview(source: string): string {
  const text = source.trim().replace(/\s+/gu, " ");
  let preview = "";
  let points = 0;
  for (const point of text) {
    if (points === 80) break;
    preview += point;
    points++;
  }
  return preview;
}
