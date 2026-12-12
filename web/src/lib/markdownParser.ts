import { MarkedAstBuilder } from "@incremark/core";
import type { Html } from "mdast";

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
