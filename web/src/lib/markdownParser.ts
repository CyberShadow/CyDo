import { MarkedAstBuilder } from "@incremark/core";
import type { Html } from "mdast";

interface InlineTransformContext {
  customInlineTransformers?: { html: (token: { text: string }) => Html };
}

export class CydoMarkedAstBuilder extends MarkedAstBuilder {
  constructor(...args: ConstructorParameters<typeof MarkedAstBuilder>) {
    super(...args);
    // Incremark's transformInlineToken consults this hook, but the builder
    // keeps the context private and offers no option to populate it.
    const { transformContext } = this as unknown as {
      transformContext?: InlineTransformContext | null;
    };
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
  }
}
