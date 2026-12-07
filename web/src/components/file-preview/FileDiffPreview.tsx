import type { JSX } from "preact";
import {
  highlightClass,
  renderHighlightedSource,
  useHighlight,
} from "../../highlight";
import { selectFileDiffViews, type FileDiffSource } from "../../lib/fileDiff";
import { CodePre } from "../CopyButton";
import { DiffView, HunkDiffView } from "../diff/DiffView";
import { DiffWithToggle } from "../diff/DiffWithToggle";
import { FileContentPreview } from "./FileContentPreview";
import {
  MarkdownRenderedDiff,
  MarkdownRenderedHunks,
} from "./MarkdownRenderedDiff";
import { SourceRenderedToggle } from "./SourceRenderedToggle";
import { SvgRenderedDiff } from "./SvgRenderedDiff";

function PatchSource({ text }: { text: string }) {
  const { tokens, pending } = useHighlight(text, "diff");
  return (
    <CodePre class={highlightClass(pending, "write-content")} copyText={text}>
      {renderHighlightedSource(text, tokens)}
    </CodePre>
  );
}

export function FileDiffPreview({
  path,
  source,
  agentReported,
  raw,
}: {
  path: string | undefined;
  source: FileDiffSource;
  agentReported?: boolean;
  raw?: { text: string; language: string | null };
}): JSX.Element {
  let preview: JSX.Element;
  if (source.kind === "content") {
    preview = (
      <FileContentPreview
        filePath={path}
        agentReported={agentReported}
        content={source.content}
      />
    );
  } else {
    let sourceView: JSX.Element;
    if (source.kind === "patch") {
      sourceView = <PatchSource text={source.patchText} />;
    } else if (
      source.kind === "fragments" ||
      (source.kind === "texts" && !source.hunks)
    ) {
      sourceView = (
        <DiffView
          oldStr={source.oldText}
          newStr={source.newText}
          filePath={path}
        />
      );
    } else {
      sourceView = <HunkDiffView hunks={source.hunks!} filePath={path} />;
    }
    const rendered = selectFileDiffViews(path, source);
    if (!rendered) {
      preview = sourceView;
    } else {
      const renderedView =
        rendered.kind === "markdown-hunks" ? (
          <MarkdownRenderedHunks hunks={rendered.hunks} />
        ) : rendered.kind === "markdown-fragments" ||
          rendered.format === "markdown" ? (
          <MarkdownRenderedDiff
            oldText={rendered.oldText}
            newText={rendered.newText}
          />
        ) : (
          <SvgRenderedDiff
            oldText={rendered.oldText}
            newText={rendered.newText}
          />
        );
      preview = (
        <SourceRenderedToggle
          defaultSource
          sourceView={sourceView}
          renderedView={renderedView}
        />
      );
    }
  }

  return raw ? (
    <DiffWithToggle rawText={raw.text} rawLanguage={raw.language}>
      {preview}
    </DiffWithToggle>
  ) : (
    preview
  );
}
