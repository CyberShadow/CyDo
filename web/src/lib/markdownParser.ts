import { MarkedAstBuilder } from "@incremark/core";
import { decodeString } from "micromark-util-decode-string";
import type {
  Definition,
  Html,
  ImageReference,
  LinkReference,
  Nodes,
  PhrasingContent,
  RootContent,
} from "mdast";

export type MarkdownMode = "chat" | "document";

export function markdownBreaks(mode: MarkdownMode): boolean {
  return mode === "chat";
}

interface BlockToken {
  raw: string;
  type: string;
}

interface InlineTransformContext {
  customInlineTransformers?: { html: (token: { text: string }) => Html };
}

function directiveEnd(raw: string): number {
  let depth = 0;
  let end = 0;
  for (const line of raw.match(/[^\n]*\n|[^\n]+/g)!) {
    end += line.length;
    if (/^:::\s*[a-zA-Z0-9_-]+/.test(line)) depth++;
    else if (line.trim() === ":::" && --depth === 0) return end;
  }
  throw new Error("Missing end of a Marked directive token");
}

export class CydoMarkedAstBuilder extends MarkedAstBuilder {
  constructor(...args: ConstructorParameters<typeof MarkedAstBuilder>) {
    super(...args);
    // Incremark's transformInlineToken consults this hook, but the builder
    // keeps the context private and offers no option to populate it.
    const builder = this as unknown as {
      transformContext?: InlineTransformContext | null;
      preprocessTokens: (tokens: BlockToken[]) => BlockToken[];
    };
    const { transformContext } = builder;
    if (
      typeof transformContext !== "object" ||
      transformContext === null ||
      transformContext.customInlineTransformers !== undefined
    ) {
      throw new Error("Unexpected Incremark inline transform context");
    }
    transformContext.customInlineTransformers = {
      html: (token) => ({ type: "html", value: token.text }),
    };
    const preprocess = builder.preprocessTokens.bind(this);
    builder.preprocessTokens = (tokens) => {
      const processed = preprocess(tokens);
      for (const token of processed) {
        // Incremark emits the tail after the directive again as sibling
        // tokens. Keep that tail out of the directive's own source span.
        if (token.type === "container") {
          const end = directiveEnd(token.raw);
          if (token.raw.slice(end).trim()) token.raw = token.raw.slice(0, end);
        }
      }
      return processed;
    };
  }
}

// Suggestion bodies contain only single-line inline tokens. Their raw
// spellings preserve Markdown syntax without mapping container offsets.
interface InlineToken {
  raw: string;
}

const inlineSources = new WeakMap<Nodes, string>();

export function inlineTokenSource(node: Nodes): string | undefined {
  return inlineSources.get(node);
}

export class SuggestionMarkedAstBuilder extends CydoMarkedAstBuilder {
  constructor(...args: ConstructorParameters<typeof MarkedAstBuilder>) {
    super(...args);
    const { transformContext } = this as unknown as {
      transformContext: {
        transformInline: (
          tokens: InlineToken[] | undefined,
        ) => PhrasingContent[];
      };
    };
    const transformInline = transformContext.transformInline;
    transformContext.transformInline = (tokens) => {
      if (!tokens?.some((token) => token.raw === "<suggestion>"))
        return transformInline(tokens);
      return tokens.flatMap((token) => {
        const nodes = transformInline([token]);
        if (nodes.length === 1) inlineSources.set(nodes[0]!, token.raw);
        return nodes;
      });
    };
  }
}

export function referenceKey(
  node: Definition | LinkReference | ImageReference,
): string {
  return (node.label ?? node.identifier).toLowerCase().replace(/\s+/g, " ");
}

export function collectDefinitions(
  node: RootContent,
  definitions: Map<string, Definition>,
) {
  if (node.type === "definition") {
    const key = referenceKey(node);
    if (!definitions.has(key)) definitions.set(key, node);
  } else if ("children" in node) {
    for (const child of node.children) collectDefinitions(child, definitions);
  }
}

export function decodeCharacterReferences(value: string): string {
  // Protect literal backslashes so the decoder only touches references.
  return decodeString(value.replaceAll("\\", "\\\\"));
}

export function referenceSuffix(node: LinkReference | ImageReference): string {
  switch (node.referenceType) {
    case "shortcut":
      return "";
    case "collapsed":
      return "[]";
    case "full":
      return `[${decodeString(node.label ?? node.identifier)}]`;
  }
}

// Incremark keeps an image's alt text as written, including code spans.
export function imageAltParts(alt: string): string[] {
  return alt.split(/`([^`]+)`/);
}
