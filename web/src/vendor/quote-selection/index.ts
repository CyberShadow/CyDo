// Vendored from https://github.com/github/quote-selection (MIT license)

import { extractFragment, quotePieces } from "./markdown";

export type QuoteLine = { text: string; quoted: boolean };

export function rangeToMarkdown(range: Range): string {
  return selectionToMarkdown(window.getSelection()!, range);
}

export function selectionToMarkdown(
  selection: Selection,
  range?: Range,
): string {
  return selectionToLines(selection, range)
    .map((line) => line.text)
    .join("\n");
}

// Selection.toString preserves the browser's rendered line breaks and skips
// unselectable text. Restore the user's selection before returning.
export function selectionToLines(
  selection: Selection,
  range?: Range,
): QuoteLine[] {
  const ranges = Array.from({ length: selection.rangeCount }, (_, index) =>
    selection.getRangeAt(index),
  );
  const input = (range ? [range] : ranges)
    .filter((range) => !range.collapsed)
    .sort((a, b) => a.compareBoundaryPoints(Range.START_TO_START, b));
  if (input.length === 0) return [];
  const { anchorNode, anchorOffset, focusNode, focusOffset, direction } =
    selection;
  const active = ranges.find(
    (range) =>
      (range.startContainer === anchorNode &&
        range.startOffset === anchorOffset &&
        range.endContainer === focusNode &&
        range.endOffset === focusOffset) ||
      (range.endContainer === anchorNode &&
        range.endOffset === anchorOffset &&
        range.startContainer === focusNode &&
        range.startOffset === focusOffset),
  );
  const renderedRange = document.createRange();
  const div = document.createElement("div");
  div.style.cssText = "position:absolute;left:-9999px;";
  document.body.appendChild(div);
  try {
    const render = (node: Node): string => {
      div.replaceChildren(node);
      renderedRange.selectNodeContents(div);
      selection.removeAllRanges();
      selection.addRange(renderedRange);
      return selection.toString();
    };

    const lines: QuoteLine[] = [];
    for (const range of input) {
      for (const piece of quotePieces(extractFragment(range, ""), render)) {
        if (lines.length > 0)
          lines.push({ text: "", quoted: piece.citation === undefined });
        if (piece.citation !== undefined)
          lines.push({ text: piece.citation, quoted: false });
        for (const text of piece.text.split("\n"))
          lines.push({ text, quoted: true });
      }
    }
    return lines;
  } finally {
    selection.removeAllRanges();
    div.remove();
    // Firefox exposes direction as read-only. A noncollapsed "none" comes
    // from Gecko's internal click flags and replays as a forward selection.
    // Replay restores noncollapsed ranges. Carets in Firefox multi-range
    // selections created via the Selection API may merge or lose direction.
    // A collapsed active range inherits the direction of an earlier range.
    const backward =
      direction === "backward" && active?.collapsed
        ? ranges.find((range) => !range.collapsed)
        : undefined;
    if (backward) {
      addDirectedRange(
        selection,
        backward.endContainer,
        backward.endOffset,
        backward.startContainer,
        backward.startOffset,
      );
    }
    for (const original of ranges) {
      if (original !== active && original !== backward) {
        selection.addRange(original);
      }
    }
    // Adding a range makes it active, so replay the active range last.
    if (active) {
      if (
        direction === undefined ||
        (direction === "backward" && !active.collapsed)
      ) {
        addDirectedRange(
          selection,
          anchorNode!,
          anchorOffset,
          focusNode!,
          focusOffset,
        );
      } else {
        selection.addRange(active);
      }
    }
  }
}

function addDirectedRange(
  selection: Selection,
  anchorNode: Node,
  anchorOffset: number,
  focusNode: Node,
  focusOffset: number,
): void {
  const anchor = document.createRange();
  anchor.setStart(anchorNode, anchorOffset);
  anchor.collapse(true);
  selection.addRange(anchor);
  selection.extend(focusNode, focusOffset);
}

export class MarkdownQuote {
  get quotedText(): string {
    const selection = window.getSelection();
    const lines = selection ? selectionToLines(selection) : [];
    return (
      lines
        .map((line) => (line.quoted ? `> ${line.text}` : line.text))
        .join("\n") + "\n\n"
    );
  }
}
