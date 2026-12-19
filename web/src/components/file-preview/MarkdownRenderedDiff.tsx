import { useLayoutEffect, useState } from "preact/hooks";
import HtmlDiff from "htmldiff-js";
import renderToString from "preact-render-to-string";
import { sanitizeHtml } from "../../sanitize";
import { Markdown } from "../Markdown";
import { HunkDiffHeader } from "../diff/DiffView";
import type { DiffHunk } from "../../lib/patches";

export function MarkdownRenderedDiff({
  oldText,
  newText,
}: {
  oldText: string;
  newText: string;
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

  return (
    <div
      class="markdown markdown-document markdown-diff"
      dangerouslySetInnerHTML={{ __html: diffHtml }}
    />
  );
}

export function MarkdownRenderedHunks({
  hunks,
}: {
  hunks: readonly DiffHunk[];
}) {
  return (
    <div class="markdown-hunk-diff">
      {hunks.map((hunk, index) => {
        const oldLines: string[] = [];
        const newLines: string[] = [];
        for (const line of hunk.lines) {
          const prefix = line[0];
          if (prefix === " " || prefix === "-") oldLines.push(line.slice(1));
          if (prefix === " " || prefix === "+") newLines.push(line.slice(1));
        }
        return (
          <section key={index}>
            <HunkDiffHeader hunk={hunk} />
            <MarkdownRenderedDiff
              oldText={oldLines.join("\n")}
              newText={newLines.join("\n")}
            />
          </section>
        );
      })}
    </div>
  );
}
