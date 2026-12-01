import type { ComponentChildren } from "preact";
import {
  highlightClass,
  useHighlight,
  renderHighlightedSource,
} from "../../highlight";
import { CodePre } from "../CopyButton";
import { SourceRenderedToggle } from "../file-preview/SourceRenderedToggle";

export function DiffWithToggle({
  children,
  rawText,
  rawLanguage = "diff",
  defaultSource = false,
}: {
  children: ComponentChildren;
  rawText: string;
  rawLanguage?: string | null;
  defaultSource?: boolean;
}) {
  const { tokens, pending } = useHighlight(rawText, rawLanguage);
  return (
    <SourceRenderedToggle
      defaultSource={defaultSource}
      sourceView={
        <CodePre
          class={highlightClass(pending, "write-content")}
          copyText={rawText}
        >
          {renderHighlightedSource(rawText, tokens)}
        </CodePre>
      }
      renderedView={<>{children}</>}
    />
  );
}
