import { useLayoutEffect, useState } from "preact/hooks";
import HtmlDiff from "htmldiff-js";
import renderToString from "preact-render-to-string";
import { sanitizeHtml } from "../../sanitize";
import {
  highlightClass,
  useHighlight,
  renderHighlightedSource,
} from "../../highlight";
import { DiffView } from "../diff/DiffView";
import { CodePre } from "../CopyButton";
import { Markdown } from "../Markdown";
import { SourceRenderedToggle } from "./SourceRenderedToggle";

export function MarkdownDiffPreview({
  oldText,
  newText,
  filePath,
  sourceText,
  defaultSource = true,
}: {
  oldText: string;
  newText: string;
  filePath?: string;
  sourceText?: string;
  defaultSource?: boolean;
}) {
  const [diffHtml, setDiffHtml] = useState("");
  // renderToString runs Preact's hooks and clears the current component.
  // Serialize after the client render pass.
  useLayoutEffect(() => {
    const oldHtml = renderToString(
      <Markdown text={oldText} staticRendering documentMode />,
    );
    const newHtml = renderToString(
      <Markdown text={newText} staticRendering documentMode />,
    );
    setDiffHtml(sanitizeHtml(HtmlDiff.execute(oldHtml, newHtml)));
  }, [oldText, newText]);

  const { tokens: patchTokens, pending } = useHighlight(
    sourceText ?? "",
    "diff",
  );

  return (
    <SourceRenderedToggle
      defaultSource={defaultSource}
      sourceView={
        sourceText != null ? (
          <CodePre
            class={highlightClass(pending, "write-content")}
            copyText={sourceText}
          >
            {renderHighlightedSource(sourceText, patchTokens)}
          </CodePre>
        ) : (
          <DiffView oldStr={oldText} newStr={newText} filePath={filePath} />
        )
      }
      renderedView={
        <div
          class="markdown markdown-document markdown-diff"
          dangerouslySetInnerHTML={{ __html: diffHtml }}
        />
      }
    />
  );
}
