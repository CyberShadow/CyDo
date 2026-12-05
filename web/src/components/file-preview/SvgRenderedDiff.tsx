import { SvgPreview } from "./FileContentPreview";

export function SvgRenderedDiff({
  oldText,
  newText,
}: {
  oldText: string;
  newText: string;
}) {
  return (
    <div class="svg-diff-preview">
      {oldText !== "" && (
        <div class="svg-diff-side">
          <div class="svg-diff-label">Before</div>
          <SvgPreview content={oldText} />
        </div>
      )}
      {newText !== "" && (
        <div class="svg-diff-side">
          <div class="svg-diff-label">After</div>
          <SvgPreview content={newText} />
        </div>
      )}
    </div>
  );
}
