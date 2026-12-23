import type { RootContent } from "mdast";
import type { FunctionComponent } from "preact";
import { memo } from "preact/compat";
import { useMemo, useRef, useState } from "preact/hooks";
import { createIncremarkParser } from "@incremark/core";
import type { BlockRange } from "../lib/rawHtml";
import {
  CydoMarkedAstBuilder,
  markdownBreaks,
  SuggestionMarkedAstBuilder,
} from "../lib/markdownParser";
import {
  highlightClass,
  useHighlight,
  renderHighlightedSource,
} from "../highlight";
import { MdastRenderer, StaticMarkdownContext } from "./MdastRenderer";
import { CodePre } from "./CopyButton";
import sourceOnIcon from "../icons/source-on-14.svg?raw";
import sourceOffIcon from "../icons/source-off-14.svg?raw";
export { sourceOnIcon, sourceOffIcon };

interface Props {
  text: string;
  class?: string;
  enableSourceToggle?: boolean;
  staticRendering?: boolean;
  stableBlocks?: boolean;
  documentMode?: boolean;
  suggestions?: boolean;
  streaming?: boolean;
  "data-testid"?: string;
  "data-block-type"?: string;
}

export const Markdown: FunctionComponent<Props> = memo(
  ({
    text,
    class: className,
    enableSourceToggle = true,
    staticRendering = false,
    stableBlocks = false,
    documentMode = false,
    suggestions = false,
    streaming = false,
    ...rest
  }: Props) => {
    const [showRaw, setShowRaw] = useState(false);

    const prevTextRef = useRef("");
    const revision = useRef(0);
    const parser = useMemo(() => {
      prevTextRef.current = "";
      revision.current++;
      return createIncremarkParser({
        gfm: true,
        astBuilder:
          suggestions && !documentMode
            ? SuggestionMarkedAstBuilder
            : CydoMarkedAstBuilder,
        breaks: markdownBreaks(documentMode ? "document" : "chat"),
      } as Parameters<typeof createIncremarkParser>[0]);
    }, [documentMode, suggestions]);

    // Incremark slices its input using offsets that Marked computes after
    // normalizing carriage returns.
    const source = text.replace(/\r\n?/g, "\n");
    const { ast, blockRanges, pendingBlocks } = useMemo(() => {
      if (stableBlocks || !source.startsWith(prevTextRef.current)) {
        parser.reset();
        prevTextRef.current = "";
        if (!stableBlocks) revision.current++;
      }
      const update = parser.append(source.slice(prevTextRef.current.length));
      prevTextRef.current = source;
      const blockRanges = new Map<RootContent, BlockRange>();
      if (!staticRendering || stableBlocks) {
        for (const block of [
          ...parser.getCompletedBlocks(),
          ...update.pending,
        ]) {
          blockRanges.set(block.node, {
            start: block.startOffset,
            end: block.endOffset,
          });
        }
      }
      return {
        ast: update.ast,
        blockRanges,
        pendingBlocks: new Set(update.pending.map((block) => block.node)),
      };
    }, [parser, source, staticRendering, stableBlocks]);
    const { tokens, pending } = useHighlight(showRaw ? text : null, "markdown");
    if (!text) return null;

    if (staticRendering) {
      return (
        <StaticMarkdownContext.Provider value={true}>
          <MdastRenderer
            ast={ast}
            blockRanges={blockRanges}
            source={source}
            rawHtml={documentMode}
            suggestions={suggestions && !documentMode}
            stableBlocks={stableBlocks}
            pendingBlocks={streaming ? pendingBlocks : undefined}
          />
        </StaticMarkdownContext.Provider>
      );
    }

    const containerClass = `markdown${documentMode ? " markdown-document" : ""}${className ? ` ${className}` : ""}`;

    if (!enableSourceToggle) {
      return (
        <div class={containerClass} {...rest}>
          <MdastRenderer
            key={stableBlocks ? undefined : revision.current}
            ast={ast}
            blockRanges={blockRanges}
            source={source}
            rawHtml={documentMode}
            suggestions={suggestions && !documentMode}
            stableBlocks={stableBlocks}
            pendingBlocks={streaming ? pendingBlocks : undefined}
          />
        </div>
      );
    }

    return (
      <div class={`markdown-wrap ${showRaw ? "markdown-raw" : ""}`}>
        <button
          type="button"
          class="markdown-toggle-btn corner-button"
          onClick={() => {
            setShowRaw(!showRaw);
          }}
          title={showRaw ? "Show rendered" : "Show source"}
        >
          <span
            class="action-icon"
            dangerouslySetInnerHTML={{
              __html: showRaw ? sourceOnIcon : sourceOffIcon,
            }}
          />
        </button>
        {showRaw ? (
          <CodePre
            class={highlightClass(pending, "markdown-source")}
            copyText={text}
          >
            <code>{renderHighlightedSource(text, tokens)}</code>
          </CodePre>
        ) : (
          <div class={containerClass} {...rest}>
            <MdastRenderer
              key={stableBlocks ? undefined : revision.current}
              ast={ast}
              blockRanges={blockRanges}
              source={source}
              rawHtml={documentMode}
              suggestions={suggestions && !documentMode}
              stableBlocks={stableBlocks}
              pendingBlocks={streaming ? pendingBlocks : undefined}
            />
          </div>
        )}
      </div>
    );
  },
);
