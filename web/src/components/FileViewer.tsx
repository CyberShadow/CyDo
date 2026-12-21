import { DisclosureIcon } from "./DisclosureIcon";
import { applyClaudeEdit } from "../lib/claudeEdit";
import * as preact from "preact";
import { Fragment } from "preact";
import type { CSSProperties, PointerEventHandler } from "preact";
import { memo } from "preact/compat";
import { useMemo, useRef, useState } from "preact/hooks";
import { structuredPatch } from "diff";
import closeIcon from "../icons/close-14.svg?raw";
import { iconHtml } from "../icons/iconHtml";
import linesOmittedIcon from "../icons/lines-omitted.svg?raw";
import type { Block, FileEdit, TrackedFile } from "../types";
import {
  highlightClass,
  useHighlightRows,
  langFromPath,
  renderHighlightedRow,
} from "../highlight";
import { LiveFilePreview } from "./file-preview/LiveFilePreview";
import { composeHunks } from "../lib/composeHunks";
import type { PatchHunk } from "../lib/patches";
import {
  applyHunksExact,
  isPositionedHunk,
  isPositionedList,
  type HunkList,
} from "../lib/patches";
import { applyNativeChunks } from "../lib/codexApplyPatch";
import type { FileDiffSource } from "../lib/fileDiff";
import { FileDiffPreview } from "./file-preview/FileDiffPreview";
import { isMarkdownPath } from "../lib/fileFormats";
import { LocalFileDocument, useLiveFileAccess } from "./LocalFileContext";
import { Markdown } from "./Markdown";
import { CopyButton } from "./CopyButton";

// ---------------------------------------------------------------------------
// SourceContent types and helpers
// ---------------------------------------------------------------------------

/** A contiguous block of known file content at a known position. */
interface SourceFragment {
  startLine: number | null; // 1-indexed when known
  lines: string[]; // raw content lines (no diff prefix)
}

/** A view of file content as positioned fragments.
 *  `complete: true` means fragments cover the entire file.
 *  `complete: false` means there may be unknown content before/between/after
 *  fragments — gap indicators should be shown. */
interface SourceContent {
  fragments: SourceFragment[];
  complete: boolean;
}

const unknownSource: SourceContent = { fragments: [], complete: false };

function contentToSource(content: string): SourceContent {
  return {
    fragments: [{ startLine: 1, lines: content.split("\n") }],
    complete: true,
  };
}

function hunksToSource(hunks: HunkList): SourceContent {
  const fragments: SourceFragment[] = [];
  for (const hunk of hunks) {
    const lines: string[] = [];
    for (const line of hunk.lines) {
      if (line[0] === " " || line[0] === "+") lines.push(line.slice(1));
    }
    if (lines.length > 0)
      fragments.push({
        startLine: isPositionedHunk(hunk) ? hunk.newStart : null,
        lines,
      });
  }
  return { fragments, complete: false };
}

function hunksToOldSource(hunks: HunkList): SourceContent {
  const fragments: SourceFragment[] = [];
  for (const hunk of hunks) {
    const lines: string[] = [];
    for (const line of hunk.lines) {
      if (line[0] === " " || line[0] === "-") lines.push(line.slice(1));
    }
    if (lines.length > 0)
      fragments.push({
        startLine: isPositionedHunk(hunk) ? hunk.oldStart : null,
        lines,
      });
  }
  return { fragments, complete: false };
}

function sourceToContent(source: SourceContent): string | null {
  if (!source.complete) return null;
  if (source.fragments.length !== 1) return null;
  return source.fragments[0]!.lines.join("\n");
}

function computeHunksFromStrings(oldStr: string, newStr: string): PatchHunk[] {
  if (oldStr === newStr) return [];
  const patch = structuredPatch("", "", oldStr, newStr, undefined, undefined, {
    context: 3,
  });
  return patch.hunks as PatchHunk[];
}

// ---------------------------------------------------------------------------
// On-demand content resolution
// ---------------------------------------------------------------------------

/** Whole document states are null when unknown. Empty strings are known. */
interface ResolvedEdit {
  before: string | null;
  after: string | null;
  hunks: HunkList | null;
  deleted: boolean;
}

interface EditFacts {
  before: string | null;
  after: string | null;
  hunks: HunkList | null;
  replay: ((before: string) => string | null) | null;
}

function getBlockForEdit(
  edit: FileEdit,
  blocks: Map<string, Block>,
  itemIdMap: Map<string, string>,
): Block | null {
  const blockKey = itemIdMap.get(edit.toolUseId) ?? edit.toolUseId;
  return blocks.get(blockKey) ?? null;
}

function editFacts(edit: FileEdit, block: Block | null): EditFacts {
  const payload = edit.payload;
  const content = payload?.mode === "full_content" ? payload.content : null;
  if (edit.op === "delete") {
    const hunks =
      payload?.mode === "hunks" && payload.hunks.length ? payload.hunks : null;
    return { before: content, after: "", hunks, replay: null };
  }
  if (edit.source === "claude-tool") {
    const tr = (block?.result?.toolResult ?? {}) as Record<string, unknown>;
    const original =
      typeof tr.originalFile === "string" ? tr.originalFile : null;
    const hunks =
      Array.isArray(tr.structuredPatch) && tr.structuredPatch.length > 0
        ? (tr.structuredPatch as PatchHunk[])
        : null;

    if (edit.type === "write") {
      return {
        before: tr.type === "create" ? "" : original,
        after: content,
        hunks,
        replay: null,
      };
    }

    const {
      old_string: oldString,
      new_string: newString,
      replace_all: replaceAll,
    } = (block?.input ?? {}) as Record<string, unknown>;
    return {
      before: original,
      after: null,
      hunks,
      replay:
        typeof oldString === "string" && typeof newString === "string"
          ? (before) => {
              const first = before.indexOf(oldString);
              if (
                !oldString ||
                (!replaceAll &&
                  first >= 0 &&
                  before.indexOf(oldString, first + oldString.length) >= 0)
              ) {
                return null;
              }
              return applyClaudeEdit(
                before,
                oldString,
                newString,
                Boolean(replaceAll),
              );
            }
          : null,
    };
  }

  const before = edit.op === "add" ? "" : null;
  if (payload?.mode === "file_diff") {
    return {
      before: payload.before,
      after: payload.after,
      hunks: null,
      replay: null,
    };
  }
  if (payload?.mode === "chunks") {
    const { chunks } = payload;
    return {
      before,
      after: null,
      hunks: chunks,
      replay: (text) => applyNativeChunks(text, chunks),
    };
  }
  if (payload?.mode === "hunks") {
    const { hunks } = payload;
    return {
      before,
      after: null,
      hunks: hunks.length ? hunks : null,
      replay: hunks.length ? (text) => applyHunksExact(text, hunks) : null,
    };
  }
  return { before, after: content, hunks: null, replay: null };
}

function resolveEdit(
  facts: EditFacts,
  prev: string | null,
  deleted: boolean,
): ResolvedEdit {
  let before = facts.before ?? prev;
  let after =
    facts.after ??
    (before !== null && facts.replay ? facts.replay(before) : null);
  if (facts.replay && after === null) before = facts.before;
  if (
    before !== null &&
    after !== null &&
    (facts.before === null || facts.after === null) &&
    facts.hunks !== null &&
    isPositionedList(facts.hunks) &&
    applyHunksExact(before, facts.hunks) !== after
  ) {
    before = facts.before;
    after = facts.after;
  }
  const hunks =
    before !== null &&
    after !== null &&
    (facts.hunks === null || !isPositionedList(facts.hunks))
      ? computeHunksFromStrings(before, after)
      : facts.hunks;
  return { before, after, hunks, deleted };
}

interface ResolvedFileContent {
  resolved: Map<number, ResolvedEdit>;
  currentIndex: number;
}

export function resolveFileContent(
  file: TrackedFile,
  blocks: Map<string, Block>,
  itemIdMap: Map<string, string>,
): ResolvedFileContent | null {
  const resolved = new Map<number, ResolvedEdit>();
  let prev: string | null = null;
  let currentApplied: number | undefined;
  let latestResolved: number | undefined;

  for (const [i, edit] of file.edits.entries()) {
    if (edit.status === "cancelled") continue;
    const block =
      edit.source === "claude-tool"
        ? getBlockForEdit(edit, blocks, itemIdMap)
        : null;
    const r = resolveEdit(editFacts(edit, block), prev, edit.op === "delete");
    if (r.hunks !== null || r.after !== null) {
      resolved.set(i, r);
      latestResolved = i;
    }
    if (edit.status === "applied") {
      prev = r.after;
      currentApplied = i;
    }
  }

  return latestResolved === undefined
    ? null
    : { resolved, currentIndex: currentApplied ?? latestResolved };
}

function afterSource(edit: ResolvedEdit): SourceContent {
  return edit.after !== null
    ? contentToSource(edit.after)
    : edit.hunks
      ? hunksToSource(edit.hunks)
      : unknownSource;
}

function beforeSource(edit: ResolvedEdit): SourceContent {
  return edit.before !== null
    ? contentToSource(edit.before)
    : edit.hunks
      ? hunksToOldSource(edit.hunks)
      : unknownSource;
}

export function editDiffSource(edit: ResolvedEdit): FileDiffSource | null {
  const { before, after, hunks, deleted } = edit;
  if (hunks === null) {
    return after !== null && !deleted
      ? { kind: "content", content: after }
      : null;
  }
  if (hunks.length === 0) return null;
  return before !== null && after !== null && isPositionedList(hunks)
    ? { kind: "texts", oldText: before, newText: after, hunks }
    : { kind: "hunks", hunks };
}

type CumulativeDiff =
  | {
      kind: "diff";
      source: Extract<FileDiffSource, { kind: "hunks" | "texts" }> & {
        hunks: PatchHunk[];
      };
    }
  | { kind: "empty" }
  | {
      kind: "unavailable";
      editIndex: number;
      reason: "no-line-diff" | "unpositioned";
    };

export function cumulativeDiffThrough(
  file: TrackedFile,
  resolved: Map<number, ResolvedEdit>,
  endIdx: number,
): CumulativeDiff {
  const edits: (ResolvedEdit & { hunks: PatchHunk[] })[] = [];
  let whole = true;
  for (let i = 0; i <= endIdx; i++) {
    if (file.edits[i]!.status === "cancelled") continue;
    const edit = resolved.get(i);
    if (!edit || edit.hunks === null)
      return { kind: "unavailable", editIndex: i, reason: "no-line-diff" };
    if (!isPositionedList(edit.hunks))
      return { kind: "unavailable", editIndex: i, reason: "unpositioned" };
    whole &&= edit.before !== null && edit.after !== null;
    edits.push({ ...edit, hunks: edit.hunks });
  }
  if (edits.length === 0) return { kind: "empty" };
  if (whole) {
    const oldText = edits[0]!.before!;
    const newText = edits.at(-1)!.after!;
    const hunks = computeHunksFromStrings(oldText, newText);
    return hunks.length
      ? { kind: "diff", source: { kind: "texts", oldText, newText, hunks } }
      : { kind: "empty" };
  }

  let hunks: PatchHunk[] = [];
  let previousAfter: string | null = null;
  for (const edit of edits) {
    if (
      previousAfter !== null &&
      edit.before !== null &&
      previousAfter !== edit.before
    ) {
      hunks = composeHunks(
        hunks,
        computeHunksFromStrings(previousAfter, edit.before),
      );
    }
    hunks = composeHunks(hunks, edit.hunks);
    previousAfter = edit.after;
  }
  return hunks.length
    ? { kind: "diff", source: { kind: "hunks", hunks } }
    : { kind: "empty" };
}

function computeDiffstatFromHunks(hunks: HunkList): {
  added: number;
  removed: number;
} {
  let added = 0;
  let removed = 0;
  for (const hunk of hunks) {
    for (const line of hunk.lines) {
      if (line[0] === "+") added++;
      else if (line[0] === "-") removed++;
    }
  }
  return { added, removed };
}

// ---------------------------------------------------------------------------
// Props
// ---------------------------------------------------------------------------

export type ViewMode = "source" | "diff" | "cumulative" | "rendered" | "live";

export function fileViewerModeForSelection(
  previous: ViewMode | undefined,
  path: string,
  hasResolvedEdits: boolean,
  liveAvailable: boolean,
): ViewMode {
  if (liveAvailable && !hasResolvedEdits) return "live";
  if (previous && (previous !== "live" || liveAvailable)) return previous;
  return isMarkdownPath(path) ? "rendered" : "source";
}

interface FileViewerProps {
  linkedFiles: readonly string[];
  trackedFiles: Map<string, TrackedFile>;
  blocks: Map<string, Block>;
  selectedFile: string | null;
  selectedEditIndex: number | null;
  viewMode?: ViewMode;
  height: number;
  itemIdMap: Map<string, string>;
  onSelectFile: (path: string) => void;
  onSelectEdit: (index: number | null) => void;
  onChangeViewMode: (mode: ViewMode) => void;
  onClose: () => void;
  onResize: (height: number) => void;
  onScrollToToolCall: (toolUseId: string) => void;
}

// ---------------------------------------------------------------------------
// File tree
// ---------------------------------------------------------------------------

interface TreeNode {
  label: string;
  fullPath: string;
  isLeaf: boolean;
  children: TreeNode[];
}

function buildFileTree(paths: string[]): TreeNode[] {
  interface RawNode {
    children: Map<string, RawNode>;
    filePath?: string;
  }

  const root: RawNode = { children: new Map() };

  for (const path of paths) {
    const parts = path.split("/").filter(Boolean);
    let node = root;
    for (let i = 0; i < parts.length; i++) {
      const part = parts[i]!;
      if (!node.children.has(part)) {
        node.children.set(part, { children: new Map() });
      }
      node = node.children.get(part)!;
      if (i === parts.length - 1) {
        node.filePath = path;
      }
    }
  }

  function convertLeaf(node: RawNode, label: string): TreeNode {
    const childNodes: TreeNode[] = [];
    for (const [childLabel, childNode] of node.children) {
      childNodes.push(convertCoalescing(childNode, childLabel));
    }
    childNodes.sort((a, b) => {
      if (!a.isLeaf && b.isLeaf) return -1;
      if (a.isLeaf && !b.isLeaf) return 1;
      return a.label.localeCompare(b.label);
    });
    return {
      label,
      fullPath: node.filePath ?? "",
      isLeaf: !!node.filePath && node.children.size === 0,
      children: childNodes,
    };
  }

  function convertCoalescing(node: RawNode, label: string): TreeNode {
    if (node.filePath && node.children.size === 0) {
      return { label, fullPath: node.filePath, isLeaf: true, children: [] };
    }
    // Single-child non-leaf: coalesce
    if (node.children.size === 1 && !node.filePath) {
      const [childLabel, childNode] = [...node.children.entries()][0]!;
      const merged = convertCoalescing(childNode, childLabel);
      return { ...merged, label: `${label}/${merged.label}` };
    }
    return convertLeaf(node, label);
  }

  const rootChildren: TreeNode[] = [];
  for (const [childLabel, childNode] of root.children) {
    rootChildren.push(convertCoalescing(childNode, childLabel));
  }
  rootChildren.sort((a, b) => {
    if (!a.isLeaf && b.isLeaf) return -1;
    if (a.isLeaf && !b.isLeaf) return 1;
    return a.label.localeCompare(b.label);
  });
  return rootChildren;
}

export function firstTreePath(paths: string[]): string | undefined {
  let node = buildFileTree(paths)[0];
  while (node && !node.isLeaf) node = node.children[0];
  return node?.fullPath;
}

function FileTreeNode({
  node,
  depth,
  selectedFile,
  onSelectFile,
}: {
  node: TreeNode;
  depth: number;
  selectedFile: string | null;
  onSelectFile: (path: string) => void;
}) {
  const [expanded, setExpanded] = useState(true);

  if (node.isLeaf) {
    return (
      <div
        class={`file-tree-item${
          selectedFile === node.fullPath ? " selected" : ""
        }`}
        style={{ "--depth": depth } as CSSProperties}
        onClick={() => {
          onSelectFile(node.fullPath);
        }}
        title={node.fullPath}
      >
        {node.label}
      </div>
    );
  }

  return (
    <Fragment>
      <div
        class="file-tree-item directory"
        style={{ "--depth": depth } as CSSProperties}
        onClick={() => {
          setExpanded(!expanded);
        }}
      >
        <DisclosureIcon open={expanded} />
        {node.label}
      </div>
      {expanded &&
        node.children.map((child, i) => (
          <FileTreeNode
            key={i}
            node={child}
            depth={depth + 1}
            selectedFile={selectedFile}
            onSelectFile={onSelectFile}
          />
        ))}
    </Fragment>
  );
}

// ---------------------------------------------------------------------------
// Content viewer
// ---------------------------------------------------------------------------

function SourceGapIcon() {
  return (
    <span
      class="source-gap-icon"
      aria-hidden="true"
      dangerouslySetInnerHTML={iconHtml(linesOmittedIcon)}
    />
  );
}

function gapElement(
  key: string,
  gapStart: number,
  gapEnd: number,
  gutterWidth: string,
) {
  return (
    <div key={key} class="source-gap">
      <span class="source-gutter" style={{ minWidth: gutterWidth }}>
        {gapStart === gapEnd ? `${gapStart}` : `${gapStart}-${gapEnd}`}
      </span>
      <span class="source-gap-label">
        <SourceGapIcon />
        {gapEnd - gapStart + 1} lines not available
      </span>
    </div>
  );
}

function FragmentSourceView({
  source,
  filePath,
}: {
  source: SourceContent;
  filePath: string;
}) {
  const { complete } = source;
  if (source.fragments.length === 0) {
    return (
      <div class="file-viewer-empty">
        Source is unavailable for this selection.
      </div>
    );
  }

  const text = sourceToContent(source);
  const fragments =
    text === null
      ? source.fragments
      : [{ startLine: 1, lines: text.split(/\r?\n/) }];
  const lang = langFromPath(filePath);
  const { tokens: tokenLines, pending } = useHighlightRows(
    fragments.flatMap((fragment) => fragment.lines),
    lang,
  );

  // Compute max line number for gutter width
  let maxLineNum = 0;
  for (const frag of fragments) {
    if (frag.startLine === null) continue;
    maxLineNum = Math.max(maxLineNum, frag.startLine + frag.lines.length - 1);
  }
  const gutterWidth = `${String(maxLineNum).length}ch`;

  const elements: preact.JSX.Element[] = [];
  let tokenIdx = 0;
  let prevEnd = 0; // end line of previous fragment (0 = none)

  for (let fi = 0; fi < fragments.length; fi++) {
    const frag = fragments[fi]!;

    // Gap indicator before this fragment
    if (frag.startLine === null) {
      elements.push(
        <div
          key={`gap-${fi}`}
          class="source-gap source-gap-standalone"
          role="img"
          aria-label="Lines not available"
          title="Lines not available"
        >
          <span class="source-gutter" style={{ minWidth: gutterWidth }} />
          <span class="source-gap-label">
            <SourceGapIcon />
          </span>
        </div>,
      );
    } else if (fi === 0 && frag.startLine > 1) {
      elements.push(
        gapElement(`gap-start`, 1, frag.startLine - 1, gutterWidth),
      );
    } else if (fi > 0 && frag.startLine > prevEnd + 1) {
      elements.push(
        gapElement(`gap-${fi}`, prevEnd + 1, frag.startLine - 1, gutterWidth),
      );
    }

    // Render fragment lines
    for (let li = 0; li < frag.lines.length; li++) {
      const lineNum = frag.startLine === null ? null : frag.startLine + li;
      const idx = tokenIdx++;
      elements.push(
        <div key={`${fi}-${li}`} class={highlightClass(pending, "source-line")}>
          <span class="source-gutter" style={{ minWidth: gutterWidth }}>
            {lineNum}
          </span>
          {renderHighlightedRow(tokenLines, idx, frag.lines[li]!)}
        </div>,
      );
    }

    if (frag.startLine !== null)
      prevEnd = frag.startLine + frag.lines.length - 1;
  }

  // Trailing gap indicator when content is incomplete
  if (!complete) {
    elements.push(
      <div
        key="gap-end"
        class="source-gap source-gap-standalone"
        role="img"
        aria-label="Lines not available"
        title="Lines not available"
      >
        <span class="source-gutter" style={{ minWidth: gutterWidth }} />
        <span class="source-gap-label">
          <SourceGapIcon />
        </span>
      </div>,
    );
  }

  return (
    <div class="code-pre-wrap">
      {text !== null && <CopyButton text={text} />}
      <pre class="file-viewer-source">{elements}</pre>
    </div>
  );
}

function FragmentMarkdownView({
  source,
  filePath,
}: {
  source: SourceContent;
  filePath: string;
}) {
  const { fragments, complete } = source;

  if (fragments.length === 0) {
    return (
      <div class="file-viewer-empty">
        Source is unavailable for this selection.
      </div>
    );
  }

  const isMarkdown = isMarkdownPath(filePath);
  if (!isMarkdown) {
    return <FragmentSourceView source={source} filePath={filePath} />;
  }

  const elements: preact.JSX.Element[] = [];
  let prevEnd = 0;

  for (let fi = 0; fi < fragments.length; fi++) {
    const frag = fragments[fi]!;

    if (frag.startLine === null) {
      elements.push(
        <div
          key={`gap-${fi}`}
          class="source-gap source-gap-standalone"
          role="img"
          aria-label="Lines not available"
          title="Lines not available"
        >
          <SourceGapIcon />
        </div>,
      );
    } else if (fi === 0 && frag.startLine > 1) {
      elements.push(
        <div key="gap-start" class="source-gap">
          <span class="source-gap-rendered-label">
            <SourceGapIcon />
            Lines 1-{frag.startLine - 1} not available
          </span>
        </div>,
      );
    } else if (fi > 0 && frag.startLine > prevEnd + 1) {
      elements.push(
        <div key={`gap-${fi}`} class="source-gap">
          <span class="source-gap-rendered-label">
            <SourceGapIcon />
            {frag.startLine - prevEnd - 1} lines not available
          </span>
        </div>,
      );
    }

    elements.push(
      <Markdown
        key={`md-${fi}`}
        text={frag.lines.join("\n")}
        documentMode
        class="text-content"
      />,
    );
    if (frag.startLine !== null)
      prevEnd = frag.startLine + frag.lines.length - 1;
  }

  // Trailing gap indicator when content is incomplete
  if (!complete) {
    elements.push(
      <div
        key="gap-end"
        class="source-gap source-gap-standalone"
        role="img"
        aria-label="Lines not available"
        title="Lines not available"
      >
        <SourceGapIcon />
      </div>,
    );
  }

  const layout = complete
    ? "complete"
    : fragments
        .map(({ startLine, lines }) => `${startLine ?? "?"}:${lines.length}`)
        .join(",");
  return (
    <LocalFileDocument key={layout} filePath={filePath} agentReported>
      {elements}
    </LocalFileDocument>
  );
}

const ContentViewer = memo(function ContentViewer({
  filePath,
  liveAvailable,
  hasEditHistory,
  displaySource,
  diffSource,
  cumulative,
  isDeleted,
  viewMode,
  onChangeViewMode,
}: {
  filePath: string;
  liveAvailable: boolean;
  hasEditHistory: boolean;
  displaySource: SourceContent;
  diffSource: FileDiffSource | null;
  cumulative: CumulativeDiff;
  isDeleted: boolean;
  viewMode: ViewMode;
  onChangeViewMode: (mode: ViewMode) => void;
}) {
  const isMarkdown = isMarkdownPath(filePath);

  return (
    <div class="content-viewer">
      <div class="tabs content-viewer-tabs">
        {hasEditHistory && (
          <>
            <button
              class={viewMode === "source" ? "active" : ""}
              onClick={() => {
                onChangeViewMode("source");
              }}
            >
              Source
            </button>
            <button
              class={viewMode === "diff" ? "active" : ""}
              onClick={() => {
                onChangeViewMode("diff");
              }}
            >
              Diff
            </button>
            <button
              class={viewMode === "cumulative" ? "active" : ""}
              onClick={() => {
                onChangeViewMode("cumulative");
              }}
            >
              Cumulative
            </button>
            {isMarkdown && (
              <button
                class={viewMode === "rendered" ? "active" : ""}
                onClick={() => {
                  onChangeViewMode("rendered");
                }}
              >
                Rendered
              </button>
            )}
          </>
        )}
        {liveAvailable && (
          <button
            class={viewMode === "live" ? "active" : ""}
            onClick={() => {
              onChangeViewMode("live");
            }}
          >
            Live
          </button>
        )}
      </div>
      <div class="content-viewer-body">
        {isDeleted && viewMode !== "live" && (
          <div class="file-viewer-empty">File deleted in this change.</div>
        )}
        {viewMode === "source" && (
          <FragmentSourceView source={displaySource} filePath={filePath} />
        )}
        {viewMode === "diff" &&
          (diffSource ? (
            <FileDiffPreview path={filePath} source={diffSource} />
          ) : (
            <div class="file-viewer-empty">
              No diff available for this edit.
            </div>
          ))}
        {viewMode === "cumulative" &&
          (cumulative.kind === "diff" ? (
            <FileDiffPreview path={filePath} source={cumulative.source} />
          ) : (
            <div class="file-viewer-empty">
              {cumulative.kind === "unavailable"
                ? `Cumulative diff unavailable: edit #${cumulative.editIndex + 1} has no ${cumulative.reason === "unpositioned" ? "positioned " : ""}line diff.`
                : "No cumulative changes."}
            </div>
          ))}
        {viewMode === "rendered" && (
          <FragmentMarkdownView source={displaySource} filePath={filePath} />
        )}
        {viewMode === "live" && (
          <LiveFilePreview key={filePath} path={filePath} />
        )}
      </div>
    </div>
  );
});

// ---------------------------------------------------------------------------
// Edit history
// ---------------------------------------------------------------------------

function EditHistory({
  file,
  resolvedEdits,
  selectedEditIndex,
  onSelectEdit,
  onScrollToToolCall,
}: {
  file: TrackedFile;
  resolvedEdits: Map<number, ResolvedEdit>;
  selectedEditIndex: number | null;
  onSelectEdit: (index: number | null) => void;
  onScrollToToolCall: (toolUseId: string) => void;
}) {
  return (
    <div class="edit-history">
      {file.edits.map((edit, i) => {
        const r = resolvedEdits.get(i);
        let diffstat: { added: number; removed: number } | null = null;
        if (r && r.hunks?.length) {
          diffstat = computeDiffstatFromHunks(r.hunks);
        }
        const label =
          edit.op === "delete"
            ? "Delete"
            : edit.op === "add"
              ? "Add"
              : edit.op === "update"
                ? "Patch"
                : edit.type === "edit"
                  ? "Edit"
                  : "Write";
        return (
          <div
            key={i}
            class={`edit-history-item${
              selectedEditIndex === i ? " selected" : ""
            }${edit.status ? ` ${edit.status}` : ""}`}
            onClick={() => {
              const deselecting = selectedEditIndex === i;
              onSelectEdit(deselecting ? null : i);
              if (!deselecting) onScrollToToolCall(edit.toolUseId);
            }}
          >
            <span class="edit-history-num">#{i + 1}</span>
            <span class="edit-type">{label}</span>
            {edit.status && <span class="edit-status">{edit.status}</span>}
            {diffstat && (
              <span class="edit-diffstat">
                {diffstat.added > 0 && (
                  <span class="diffstat-added">+{diffstat.added}</span>
                )}
                {diffstat.removed > 0 && (
                  <span class="diffstat-removed">-{diffstat.removed}</span>
                )}
              </span>
            )}
          </div>
        );
      })}
    </div>
  );
}

// ---------------------------------------------------------------------------
// Main FileViewer component
// ---------------------------------------------------------------------------

export function FileViewer({
  linkedFiles,
  trackedFiles,
  blocks,
  selectedFile,
  selectedEditIndex,
  viewMode,
  height,
  itemIdMap,
  onSelectFile,
  onSelectEdit,
  onChangeViewMode,
  onClose,
  onResize,
  onScrollToToolCall,
}: FileViewerProps) {
  const liveAvailable = useLiveFileAccess(selectedFile) !== null;
  const paths = [...new Set([...trackedFiles.keys(), ...linkedFiles])];
  const treeNodes = buildFileTree(paths);
  const file = selectedFile ? trackedFiles.get(selectedFile) : undefined;
  const containerRef = useRef<HTMLDivElement>(null);

  // Resolve file content on-demand — only computed when the viewer is open
  // and a file is selected.  useMemo ensures we don't recompute on every render
  // unless the file or messages actually change.
  const resolved = useMemo(
    () => (file ? resolveFileContent(file, blocks, itemIdMap) : null),
    [file, blocks, itemIdMap],
  );
  const selectedHistoryIndex =
    selectedEditIndex !== null &&
    file?.edits[selectedEditIndex]?.status === "cancelled"
      ? null
      : selectedEditIndex;
  const selectedIndex = selectedHistoryIndex ?? resolved?.currentIndex;
  const edit =
    selectedIndex === undefined
      ? undefined
      : resolved?.resolved.get(selectedIndex);
  const cumulative = useMemo<CumulativeDiff>(() => {
    if (!file) return { kind: "empty" };
    return cumulativeDiffThrough(
      file,
      resolved?.resolved ?? new Map<number, ResolvedEdit>(),
      selectedEditIndex ?? file.edits.length - 1,
    );
  }, [file, resolved, selectedEditIndex]);

  const displaySource = useMemo(() => {
    if (!file || !resolved || !edit) return unknownSource;
    const source = edit.deleted ? beforeSource(edit) : afterSource(edit);
    if (edit.deleted || source.complete) return source;
    const throughEdit =
      selectedIndex === (selectedEditIndex ?? file.edits.length - 1)
        ? cumulative
        : cumulativeDiffThrough(file, resolved.resolved, selectedIndex!);
    return throughEdit.kind === "diff"
      ? hunksToSource(throughEdit.source.hunks)
      : source;
  }, [file, resolved, edit, selectedIndex, selectedEditIndex, cumulative]);

  let diffEdit = edit;
  if (selectedHistoryIndex === null && edit) {
    for (const candidate of resolved?.resolved.values() ?? [])
      diffEdit = candidate;
  }
  const diffSource = useMemo(
    () => (diffEdit ? editDiffSource(diffEdit) : null),
    [diffEdit],
  );
  const hasEditHistory = !!file?.edits.length;

  const handlePointerDown = (e: PointerEvent) => {
    e.preventDefault();
    const startY = e.clientY;
    const startHeight = height;
    const onMove = (e: PointerEvent) => {
      const newHeight = Math.max(100, startHeight + (e.clientY - startY));
      if (containerRef.current) {
        containerRef.current.style.height = `${newHeight}px`;
      }
    };
    const onUp = (e: PointerEvent) => {
      document.removeEventListener("pointermove", onMove);
      document.removeEventListener("pointerup", onUp);
      const finalHeight = Math.max(100, startHeight + (e.clientY - startY));
      onResize(finalHeight);
    };
    document.addEventListener("pointermove", onMove);
    document.addEventListener("pointerup", onUp);
  };

  return (
    <div
      ref={containerRef}
      class="file-viewer"
      style={{ height: `${height}px` }}
    >
      <div class="file-viewer-header">
        <span>Files</span>
        <button
          class="close-btn file-viewer-close"
          onClick={onClose}
          title="Close"
        >
          <span
            class="action-icon"
            dangerouslySetInnerHTML={{ __html: closeIcon }}
          />
        </button>
      </div>
      <div class="file-viewer-content">
        <div class="file-tree">
          {treeNodes.map((node, i) => (
            <FileTreeNode
              key={i}
              node={node}
              depth={0}
              selectedFile={selectedFile}
              onSelectFile={onSelectFile}
            />
          ))}
        </div>
        {selectedFile &&
        (hasEditHistory || (liveAvailable && paths.includes(selectedFile))) ? (
          <>
            <ContentViewer
              liveAvailable={liveAvailable}
              filePath={selectedFile}
              hasEditHistory={hasEditHistory}
              displaySource={displaySource}
              diffSource={diffSource}
              cumulative={cumulative}
              isDeleted={edit?.deleted ?? false}
              viewMode={
                viewMode &&
                hasEditHistory &&
                (viewMode !== "live" || liveAvailable)
                  ? viewMode
                  : fileViewerModeForSelection(
                      viewMode,
                      selectedFile,
                      resolved !== null,
                      liveAvailable,
                    )
              }
              onChangeViewMode={onChangeViewMode}
            />
            {file && hasEditHistory && (
              <EditHistory
                file={file}
                resolvedEdits={
                  resolved?.resolved ?? new Map<number, ResolvedEdit>()
                }
                selectedEditIndex={selectedEditIndex}
                onSelectEdit={onSelectEdit}
                onScrollToToolCall={onScrollToToolCall}
              />
            )}
          </>
        ) : (
          <div class="content-viewer">
            <div class="file-viewer-empty">
              Select a file to view its content
            </div>
          </div>
        )}
      </div>
      <div
        class="resize-handle"
        onPointerDown={handlePointerDown as PointerEventHandler<HTMLDivElement>}
      />
    </div>
  );
}
