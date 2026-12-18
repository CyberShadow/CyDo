import type { ComponentChildren } from "preact";
import fileViewerIcon from "../icons/file-viewer.svg?raw";
import {
  highlightClass,
  langFromPath,
  renderHighlightedSource,
  useHighlight,
} from "../highlight";
import {
  applyPatchChanges,
  fileDiffSourceFromChange,
  type NormalizedFileChange,
} from "../lib/fileChanges";
import { CodePre } from "./CopyButton";
import { DiffWithToggle } from "./diff/DiffWithToggle";
import { FileDiffPreview } from "./file-preview/FileDiffPreview";
import { PathDisplay } from "./PathDisplay";

export function ApplyPatchFallback({ patchText }: { patchText: string }) {
  const { tokens: patchTokens, pending } = useHighlight(patchText, "diff");
  return (
    <CodePre
      class={highlightClass(pending, "write-content")}
      copyText={patchText}
    >
      {renderHighlightedSource(patchText, patchTokens)}
    </CodePre>
  );
}

export function ViewFileButton({
  path,
  onViewFile,
}: {
  path: string;
  onViewFile: (filePath: string) => void;
}) {
  return (
    <button
      class="msg-action-btn tool-view-file"
      onClick={(e) => {
        e.stopPropagation();
        onViewFile(path);
      }}
      title="View file"
    >
      <span
        class="action-icon"
        dangerouslySetInnerHTML={{ __html: fileViewerIcon }}
      />
    </button>
  );
}

export function FileChangeRow({
  change,
  showMeta,
  preservePatchSource = false,
  source,
  onViewFile,
  children,
}: {
  change: NormalizedFileChange;
  showMeta: boolean;
  preservePatchSource?: boolean;
  source?: string;
  onViewFile?: (filePath: string) => void;
  children?: ComponentChildren;
}) {
  const path = change.path ?? undefined;
  const diffSource = fileDiffSourceFromChange(change, preservePatchSource);
  return (
    <div class="filechange-change">
      {showMeta && (
        <div class="tool-input-field filechange-meta">
          <span class="tool-subtitle-tag">{change.label}</span>
          <FileChangePathDisplay path={change.path} />
          {change.path && onViewFile && (
            <ViewFileButton path={change.path} onViewFile={onViewFile} />
          )}
        </div>
      )}
      {diffSource && (
        <FileDiffPreview
          path={path}
          source={diffSource}
          agentReported
          raw={
            source === undefined
              ? undefined
              : {
                  text: source,
                  language:
                    diffSource.kind === "hunks" || diffSource.kind === "patch"
                      ? "diff"
                      : path
                        ? langFromPath(path)
                        : null,
                }
          }
        />
      )}
      {children}
    </div>
  );
}

export function FileChangePathDisplay({
  path,
}: {
  path: string | null | undefined;
}) {
  if (!path) return <span class="tool-subtitle-path">(unknown file)</span>;
  return <PathDisplay path={path} />;
}

export function ApplyPatchChanges({
  patchText,
  alwaysShowMeta,
  changes = applyPatchChanges(patchText),
}: {
  patchText: string;
  alwaysShowMeta: boolean;
  changes?: NormalizedFileChange[];
}) {
  if (changes.length === 0) return <ApplyPatchFallback patchText={patchText} />;
  const showMeta = alwaysShowMeta || changes.length > 1;
  return (
    <DiffWithToggle rawText={patchText}>
      <div class="filechange-list">
        {changes.map((change, i) => (
          <FileChangeRow
            key={i}
            change={change}
            showMeta={showMeta}
            preservePatchSource={true}
          />
        ))}
      </div>
    </DiffWithToggle>
  );
}
