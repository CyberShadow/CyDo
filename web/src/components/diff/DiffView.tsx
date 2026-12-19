import { h, Fragment, type ComponentChildren } from "preact";
import { diffLines, diffWordsWithSpace, type Change } from "diff";
import type { ThemedToken } from "../../highlight";
import {
  highlightClass,
  useHighlightRows,
  langFromPath,
  renderHighlightedRow,
  highlightRowAt,
  tokenStyle,
} from "../../highlight";
import { splitOutputRows } from "../../lib/outputPlan";
import {
  headerStart,
  isHunkContentRow,
  isPositionedHunk,
  type DiffHunk,
} from "../../lib/patches";

function renderDiffCode(
  pending: boolean,
  content: ComponentChildren,
  lines?: { old?: number; new?: number },
) {
  return (
    <span
      class={highlightClass(pending, "diff-code")}
      data-markdown-old-line={lines?.old}
      data-markdown-new-line={lines?.new}
    >
      {content}
    </span>
  );
}

interface AnnotatedSpan extends Pick<ThemedToken, "color" | "fontStyle"> {
  content: string;
  emphasized: boolean;
}

/** Split a diffLines change value into individual line strings. */
export function splitChangeLines(value: string): string[] {
  return Array.from(splitOutputRows(value), (row) => row.text);
}

/**
 * Overlay word-level diff segments onto syntax highlighting tokens.
 * Both cover the same text split at different boundaries; we walk both
 * in parallel, splitting at whichever boundary comes first.
 */
function overlayDiff(
  syntaxTokens: ThemedToken[] | null,
  wordChanges: Change[],
  side: "old" | "new",
): AnnotatedSpan[] {
  const relevant = wordChanges.filter((c) =>
    side === "old" ? !c.added : !c.removed,
  );

  if (!syntaxTokens) {
    return relevant.map((c) => ({
      content: c.value,
      emphasized: side === "old" ? c.removed : c.added,
    }));
  }

  const result: AnnotatedSpan[] = [];
  let tokenIndex = 0;
  let tokenOffset = 0;

  for (const change of relevant) {
    let remaining = change.value.length;
    const emphasized = side === "old" ? change.removed : change.added;

    while (remaining > 0 && tokenIndex < syntaxTokens.length) {
      const token = syntaxTokens[tokenIndex]!;
      const available = token.content.length - tokenOffset;
      const take = Math.min(remaining, available);

      result.push({
        content: token.content.slice(tokenOffset, tokenOffset + take),
        color: token.color,
        fontStyle: token.fontStyle,
        emphasized,
      });

      remaining -= take;
      tokenOffset += take;
      if (tokenOffset >= token.content.length) {
        tokenIndex++;
        tokenOffset = 0;
      }
    }
  }

  return result;
}

function renderAnnotatedSpans(
  spans: AnnotatedSpan[],
  side: "removed" | "added",
): h.JSX.Element {
  return (
    <Fragment>
      {spans.map((span, index) => (
        <span
          key={index}
          class={
            span.emphasized
              ? side === "removed"
                ? "diff-word-removed"
                : "diff-word-added"
              : undefined
          }
          style={tokenStyle(span)}
        >
          {span.content}
        </span>
      ))}
    </Fragment>
  );
}

/** Dice coefficient: ratio of shared content between two sides of a word diff. */
function wordDiffSimilarity(wordChanges: Change[]): number {
  let commonLen = 0;
  let oldLen = 0;
  let newLen = 0;
  for (const change of wordChanges) {
    if (!change.added && !change.removed) {
      commonLen += change.value.length;
      oldLen += change.value.length;
      newLen += change.value.length;
    } else if (change.removed) {
      oldLen += change.value.length;
    } else {
      newLen += change.value.length;
    }
  }
  const total = oldLen + newLen;
  return total > 0 ? (2 * commonLen) / total : 1;
}

const WORD_DIFF_THRESHOLD = 0.4;

export function pairRemovedAddedLines(
  removedLines: string[],
  addedLines: string[],
): Array<{ changes: Change[]; similar: boolean }> {
  const pairCount = Math.min(removedLines.length, addedLines.length);
  const result: Array<{ changes: Change[]; similar: boolean }> = [];
  for (let i = 0; i < pairCount; i++) {
    const words = diffWordsWithSpace(removedLines[i]!, addedLines[i]!);
    result.push({
      changes: words,
      similar: wordDiffSimilarity(words) >= WORD_DIFF_THRESHOLD,
    });
  }
  return result;
}

export function DiffView({
  oldStr,
  newStr,
  filePath,
}: {
  oldStr: string;
  newStr: string;
  filePath?: string;
}) {
  const lang = filePath ? langFromPath(filePath) : null;
  const { tokens: oldTokens, pending: oldPending } = useHighlightRows(
    splitChangeLines(oldStr),
    lang,
  );
  const { tokens: newTokens, pending: newPending } = useHighlightRows(
    splitChangeLines(newStr),
    lang,
  );

  const changes = diffLines(oldStr, newStr);

  const elements: h.JSX.Element[] = [];
  let oldLineIndex = 0;
  let newLineIndex = 0;

  for (let changeIndex = 0; changeIndex < changes.length; changeIndex++) {
    const change = changes[changeIndex]!;
    const lines = splitChangeLines(change.value);

    if (!change.added && !change.removed) {
      for (let i = 0; i < lines.length; i++) {
        const lineIndex = oldLineIndex++;
        newLineIndex++;
        elements.push(
          <div key={`c${lineIndex}`} class="diff-context">
            {"  "}
            {renderDiffCode(
              oldPending,
              renderHighlightedRow(oldTokens, lineIndex, lines[i]!),
            )}
          </div>,
        );
      }
    } else if (change.removed) {
      const next =
        changeIndex + 1 < changes.length ? changes[changeIndex + 1] : null;
      if (next?.added) {
        const addedLines = splitChangeLines(next.value);
        const pairCount = Math.min(lines.length, addedLines.length);

        const wordDiffs = pairRemovedAddedLines(lines, addedLines);

        for (let i = 0; i < lines.length; i++) {
          const lineIndex = oldLineIndex + i;
          if (i < pairCount && wordDiffs[i]!.similar) {
            const spans = overlayDiff(
              highlightRowAt(oldTokens, lineIndex, lines[i]!),
              wordDiffs[i]!.changes,
              "old",
            );
            elements.push(
              <div key={`r${lineIndex}`} class="diff-removed">
                {"- "}
                {renderDiffCode(
                  oldPending,
                  renderAnnotatedSpans(spans, "removed"),
                )}
              </div>,
            );
          } else {
            elements.push(
              <div key={`r${lineIndex}`} class="diff-removed">
                {"- "}
                {renderDiffCode(
                  oldPending,
                  renderHighlightedRow(oldTokens, lineIndex, lines[i]!),
                )}
              </div>,
            );
          }
        }

        for (let i = 0; i < addedLines.length; i++) {
          const lineIndex = newLineIndex + i;
          if (i < pairCount && wordDiffs[i]!.similar) {
            const spans = overlayDiff(
              highlightRowAt(newTokens, lineIndex, addedLines[i]!),
              wordDiffs[i]!.changes,
              "new",
            );
            elements.push(
              <div key={`a${lineIndex}`} class="diff-added">
                {"+ "}
                {renderDiffCode(
                  newPending,
                  renderAnnotatedSpans(spans, "added"),
                )}
              </div>,
            );
          } else {
            elements.push(
              <div key={`a${lineIndex}`} class="diff-added">
                {"+ "}
                {renderDiffCode(
                  newPending,
                  renderHighlightedRow(newTokens, lineIndex, addedLines[i]!),
                )}
              </div>,
            );
          }
        }

        oldLineIndex += lines.length;
        newLineIndex += addedLines.length;
        changeIndex++;
      } else {
        for (let i = 0; i < lines.length; i++) {
          const lineIndex = oldLineIndex++;
          elements.push(
            <div key={`r${lineIndex}`} class="diff-removed">
              {"- "}
              {renderDiffCode(
                oldPending,
                renderHighlightedRow(oldTokens, lineIndex, lines[i]!),
              )}
            </div>,
          );
        }
      }
    } else {
      for (let i = 0; i < lines.length; i++) {
        const lineIndex = newLineIndex++;
        elements.push(
          <div key={`a${lineIndex}`} class="diff-added">
            {"+ "}
            {renderDiffCode(
              newPending,
              renderHighlightedRow(newTokens, lineIndex, lines[i]!),
            )}
          </div>,
        );
      }
    }
  }

  const oldLineCount = oldStr.split("\n").length;
  const newLineCount = newStr.split("\n").length;

  return (
    <div class="diff-view" data-markdown-path={filePath}>
      <div class="diff-header">
        @@ -{oldLineCount} +{newLineCount} @@
      </div>
      {elements}
    </div>
  );
}

export function HunkDiffHeader({ hunk }: { hunk: DiffHunk }) {
  if (!isPositionedHunk(hunk)) {
    return (
      <div class="diff-header">
        {hunk.context === null ? "@@" : `@@ ${hunk.context}`}
      </div>
    );
  }
  const oldStart = headerStart(hunk.oldStart, hunk.oldLines);
  const newStart = headerStart(hunk.newStart, hunk.newLines);
  return (
    <div class="diff-header">
      @@ -{oldStart},{hunk.oldLines} +{newStart},{hunk.newLines} @@
    </div>
  );
}

export function HunkDiffView({
  hunks,
  filePath,
}: {
  hunks: readonly DiffHunk[];
  filePath?: string;
}) {
  const lang = filePath ? langFromPath(filePath) : null;

  let maxLineNum = 0;
  for (const hunk of hunks) {
    if (!isPositionedHunk(hunk)) continue;
    maxLineNum = Math.max(
      maxLineNum,
      hunk.oldStart + hunk.oldLines,
      hunk.newStart + hunk.newLines,
    );
  }
  const gutterWidth = `${String(maxLineNum).length}ch`;

  const oldLinesList: string[] = [];
  const newLinesList: string[] = [];
  for (const hunk of hunks) {
    for (const line of hunk.lines) {
      const prefix = line[0];
      const content = line.slice(1);
      if (prefix === " " || prefix === "-") oldLinesList.push(content);
      if (prefix === " " || prefix === "+") newLinesList.push(content);
    }
  }

  const { tokens: oldTokens, pending: oldPending } = useHighlightRows(
    oldLinesList,
    lang,
  );
  const { tokens: newTokens, pending: newPending } = useHighlightRows(
    newLinesList,
    lang,
  );

  const elements: h.JSX.Element[] = [];
  let rowKey = 0;
  let oldTokenIndex = 0;
  let newTokenIndex = 0;

  for (let hunkIndex = 0; hunkIndex < hunks.length; hunkIndex++) {
    const hunk = hunks[hunkIndex]!;
    const keyPrefix = `h${hunkIndex}`;
    elements.push(
      <HunkDiffHeader key={`${keyPrefix}-${rowKey++}`} hunk={hunk} />,
    );

    const positioned = isPositionedHunk(hunk);
    let oldLineNum = positioned ? hunk.oldStart : 0;
    let newLineNum = positioned ? hunk.newStart : 0;
    const lines = hunk.lines.filter(isHunkContentRow);
    let lineIndex = 0;

    while (lineIndex < lines.length) {
      const line = lines[lineIndex]!;
      const prefix = line[0];
      if (prefix === " ") {
        const content = line.slice(1);
        const oldIndex = oldTokenIndex++;
        newTokenIndex++;
        const oldNum = oldLineNum++;
        const newNum = newLineNum++;
        elements.push(
          <div key={`${keyPrefix}-${rowKey++}`} class="diff-context">
            <span
              class="diff-gutter"
              data-markdown=""
              style={{ minWidth: gutterWidth }}
            >
              {positioned ? oldNum : null}
            </span>
            <span
              class="diff-gutter"
              data-markdown=""
              style={{ minWidth: gutterWidth }}
            >
              {positioned ? newNum : null}
            </span>
            {"  "}
            {renderDiffCode(
              oldPending,
              renderHighlightedRow(oldTokens, oldIndex, content),
              positioned ? { old: oldNum, new: newNum } : undefined,
            )}
          </div>,
        );
        lineIndex++;
      } else if (prefix === "-") {
        const removeStart = lineIndex;
        while (lineIndex < lines.length && lines[lineIndex]![0] === "-") {
          lineIndex++;
        }
        const removedContents = lines
          .slice(removeStart, lineIndex)
          .map((item) => item.slice(1));

        const addStart = lineIndex;
        while (lineIndex < lines.length && lines[lineIndex]![0] === "+") {
          lineIndex++;
        }
        const addedContents = lines
          .slice(addStart, lineIndex)
          .map((item) => item.slice(1));

        const pairCount = Math.min(
          removedContents.length,
          addedContents.length,
        );
        const wordDiffs = pairRemovedAddedLines(removedContents, addedContents);

        for (let i = 0; i < removedContents.length; i++) {
          const oldIndex = oldTokenIndex++;
          const oldNum = oldLineNum++;
          if (i < pairCount && wordDiffs[i]!.similar) {
            const spans = overlayDiff(
              highlightRowAt(oldTokens, oldIndex, removedContents[i]!),
              wordDiffs[i]!.changes,
              "old",
            );
            elements.push(
              <div key={`${keyPrefix}-${rowKey++}`} class="diff-removed">
                <span
                  class="diff-gutter"
                  data-markdown=""
                  style={{ minWidth: gutterWidth }}
                >
                  {positioned ? oldNum : null}
                </span>
                <span
                  class="diff-gutter"
                  data-markdown=""
                  style={{ minWidth: gutterWidth }}
                />
                {"- "}
                {renderDiffCode(
                  oldPending,
                  renderAnnotatedSpans(spans, "removed"),
                  positioned ? { old: oldNum } : undefined,
                )}
              </div>,
            );
          } else {
            elements.push(
              <div key={`${keyPrefix}-${rowKey++}`} class="diff-removed">
                <span
                  class="diff-gutter"
                  data-markdown=""
                  style={{ minWidth: gutterWidth }}
                >
                  {positioned ? oldNum : null}
                </span>
                <span
                  class="diff-gutter"
                  data-markdown=""
                  style={{ minWidth: gutterWidth }}
                />
                {"- "}
                {renderDiffCode(
                  oldPending,
                  renderHighlightedRow(
                    oldTokens,
                    oldIndex,
                    removedContents[i]!,
                  ),
                  positioned ? { old: oldNum } : undefined,
                )}
              </div>,
            );
          }
        }

        for (let i = 0; i < addedContents.length; i++) {
          const newIndex = newTokenIndex++;
          const newNum = newLineNum++;
          if (i < pairCount && wordDiffs[i]!.similar) {
            const spans = overlayDiff(
              highlightRowAt(newTokens, newIndex, addedContents[i]!),
              wordDiffs[i]!.changes,
              "new",
            );
            elements.push(
              <div key={`${keyPrefix}-${rowKey++}`} class="diff-added">
                <span
                  class="diff-gutter"
                  data-markdown=""
                  style={{ minWidth: gutterWidth }}
                />
                <span
                  class="diff-gutter"
                  data-markdown=""
                  style={{ minWidth: gutterWidth }}
                >
                  {positioned ? newNum : null}
                </span>
                {"+ "}
                {renderDiffCode(
                  newPending,
                  renderAnnotatedSpans(spans, "added"),
                  positioned ? { new: newNum } : undefined,
                )}
              </div>,
            );
          } else {
            elements.push(
              <div key={`${keyPrefix}-${rowKey++}`} class="diff-added">
                <span
                  class="diff-gutter"
                  data-markdown=""
                  style={{ minWidth: gutterWidth }}
                />
                <span
                  class="diff-gutter"
                  data-markdown=""
                  style={{ minWidth: gutterWidth }}
                >
                  {positioned ? newNum : null}
                </span>
                {"+ "}
                {renderDiffCode(
                  newPending,
                  renderHighlightedRow(newTokens, newIndex, addedContents[i]!),
                  positioned ? { new: newNum } : undefined,
                )}
              </div>,
            );
          }
        }
      } else if (prefix === "+") {
        const content = line.slice(1);
        const newIndex = newTokenIndex++;
        const newNum = newLineNum++;
        elements.push(
          <div key={`${keyPrefix}-${rowKey++}`} class="diff-added">
            <span
              class="diff-gutter"
              data-markdown=""
              style={{ minWidth: gutterWidth }}
            />
            <span
              class="diff-gutter"
              data-markdown=""
              style={{ minWidth: gutterWidth }}
            >
              {positioned ? newNum : null}
            </span>
            {"+ "}
            {renderDiffCode(
              newPending,
              renderHighlightedRow(newTokens, newIndex, content),
              positioned ? { new: newNum } : undefined,
            )}
          </div>,
        );
        lineIndex++;
      } else {
        lineIndex++;
      }
    }
  }

  return (
    <div class="diff-view" data-markdown-path={filePath}>
      {elements}
    </div>
  );
}
