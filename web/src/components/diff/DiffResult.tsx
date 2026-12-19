import {
  highlightClass,
  useHighlight,
  renderHighlightedSource,
} from "../../highlight";
import { parseApplyPatchSections, parseUnifiedHunks } from "../../lib/patches";
import { parseNativeUpdateChunks } from "../../lib/codexApplyPatch";
import { ResultPre } from "../ResultPre";
import { FileDiffPreview } from "../file-preview/FileDiffPreview";
import { DiffWithToggle } from "./DiffWithToggle";

function extractStructuredDiffText(content: string): string {
  const gitDiffStart = content.search(/^diff --git /m);
  if (gitDiffStart >= 0) return content.slice(gitDiffStart);
  return content;
}

export function structuredDiffResult(content: string) {
  const structuredContent = extractStructuredDiffText(content);
  const sections = parseApplyPatchSections(structuredContent);

  if (sections.length > 0) {
    const showMeta = sections.length > 1;
    return (
      <DiffWithToggle rawText={content}>
        <div class="filechange-list">
          {sections.map((section, i) => {
            const hunks =
              section.format === "unified"
                ? parseUnifiedHunks(section.patchText)
                : section.op === "update"
                  ? parseNativeUpdateChunks(section.patchText)
                  : null;
            if (!hunks || hunks.length === 0) return null;
            return (
              <div key={i} class="filechange-change">
                {showMeta && (
                  <div class="tool-input-field filechange-meta">
                    <span class="tool-subtitle-tag">{section.op}</span>
                    <span class="tool-subtitle-path">{section.path}</span>
                  </div>
                )}
                <FileDiffPreview
                  path={section.path}
                  source={{ kind: "hunks", hunks }}
                />
              </div>
            );
          })}
        </div>
      </DiffWithToggle>
    );
  }

  const hunks = parseUnifiedHunks(structuredContent);
  if (hunks && hunks.length > 0) {
    return (
      <DiffWithToggle rawText={content}>
        <FileDiffPreview path={undefined} source={{ kind: "hunks", hunks }} />
      </DiffWithToggle>
    );
  }

  return null;
}

export function DiffResult({ content }: { content: string }) {
  const { tokens, pending } = useHighlight(content, "diff");
  return (
    structuredDiffResult(content) ?? (
      <ResultPre content={content} class={highlightClass(pending)}>
        {renderHighlightedSource(content, tokens)}
      </ResultPre>
    )
  );
}
