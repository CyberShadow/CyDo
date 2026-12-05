import { DiffView } from "../diff/DiffView";
import { SourceRenderedToggle } from "./SourceRenderedToggle";
import { MarkdownRenderedDiff } from "./MarkdownRenderedDiff";

export function MarkdownDiffPreview({
  oldText,
  newText,
  filePath,
}: {
  oldText: string;
  newText: string;
  filePath?: string;
}) {
  return (
    <SourceRenderedToggle
      defaultSource
      sourceView={
        <DiffView oldStr={oldText} newStr={newText} filePath={filePath} />
      }
      renderedView={
        <MarkdownRenderedDiff oldText={oldText} newText={newText} />
      }
    />
  );
}
