import type { RefObject } from "preact";
import { useLayoutEffect, useMemo, useRef } from "preact/hooks";
import type { ConversationOutlineEntry } from "./conversationOutline";

export interface Span {
  top: number;
  bottom: number;
}

export interface EntrySpan extends Span {
  index: number;
}

// The height of a list row with its gap, kept visible around the bracket where
// it fits.
const listContext = 27;

/**
 * The contiguous range of entries the bracket encloses, from their spans in
 * reverse order. Ends with the last entry starting above the view's bottom, and
 * extends upwards over entries on screen, and over one more while the content
 * above fills at least a quarter of the view.
 */
export function selectRange(spans: Iterable<EntrySpan>, view: Span) {
  let first = -1;
  let last = -1;
  let firstTop = 0;
  for (const { index, top, bottom } of spans) {
    if (top >= view.bottom) continue;
    if (last < 0) last = index;
    else if (
      bottom <= view.top &&
      firstTop - view.top < (view.bottom - view.top) / 4
    )
      break;
    first = index;
    firstTop = top;
  }
  return last < 0 ? undefined : { first, last };
}

/** The scrollTop closest to the current one that shows the bracket with up to one row of context. */
export function scrollToShow(
  bracket: Span,
  scrollTop: number,
  clientHeight: number,
  scrollHeight: number,
) {
  const spare = (clientHeight - (bracket.bottom - bracket.top)) / 2;
  const context = Math.min(Math.max(spare, 0), listContext);
  const showTop = bracket.top - context;
  const showBottom = bracket.bottom + context - clientHeight;
  // The bounds swap for a bracket taller than the list, which then stays filled.
  const target = Math.min(
    Math.max(scrollTop, Math.min(showTop, showBottom)),
    Math.max(showTop, showBottom),
  );
  return Math.min(Math.max(target, 0), scrollHeight - clientHeight);
}

// The spans of the entries in the transcript, walking up from the last row that
// starts above the view's bottom edge.
function* entrySpans(
  inner: Element,
  view: Span,
  entries: readonly ConversationOutlineEntry[],
  firstIndexByMessage: ReadonlyMap<string, number>,
): Generator<EntrySpan> {
  const rows = inner.children;
  let low = 0;
  let high = rows.length;
  while (low < high) {
    const middle = (low + high) >> 1;
    if (rows[middle]!.getBoundingClientRect().top < view.bottom)
      low = middle + 1;
    else high = middle;
  }
  for (
    let row: Element | null | undefined = rows[low - 1];
    row;
    row = row.previousElementSibling
  ) {
    const messageKey = row.getAttribute("data-outline-key");
    if (messageKey === null) continue;
    const firstIndex = firstIndexByMessage.get(messageKey);
    if (firstIndex === undefined) continue;
    let index = firstIndex;
    while (entries[index + 1]?.messageKey === messageKey) index++;
    const box = row.getBoundingClientRect();
    // Measuring inside a row off screen would lay out the contents that
    // content-visibility skips.
    const measureBlocks =
      box.bottom > view.top &&
      box.top < view.bottom &&
      !row.classList.contains("show-source");
    for (; index >= firstIndex; index--) {
      const { blockKey } = entries[index]!;
      let span: DOMRect = box;
      if (measureBlocks && blockKey !== undefined) {
        const block = row.querySelector(
          `[data-outline-key="${CSS.escape(blockKey)}"]`,
        );
        // The pane can commit before the transcript does.
        if (!block) continue;
        span = block.getBoundingClientRect();
      }
      yield { index, top: span.top, bottom: span.bottom };
    }
  }
}

// The first entry with a row in the transcript, for when none starts above the
// view's bottom edge.
function firstRenderedEntry(
  inner: Element,
  firstIndexByMessage: ReadonlyMap<string, number>,
) {
  for (const row of inner.children) {
    const index = firstIndexByMessage.get(
      row.getAttribute("data-outline-key") ?? "",
    );
    if (index !== undefined) return { first: index, last: index };
  }
  return undefined;
}

/**
 * Keeps the bracket in the overview list around the entries the transcript
 * shows, and positions the list on it when opening.
 */
export function useOverviewPosition({
  listRef,
  bracketRef,
  transcript,
  entries,
  mobile,
}: {
  listRef: RefObject<HTMLOListElement>;
  bracketRef: RefObject<HTMLLIElement>;
  transcript: RefObject<HTMLElement>;
  entries: readonly ConversationOutlineEntry[];
  mobile: boolean;
}) {
  const firstIndexByMessage = useMemo(() => {
    const indices = new Map<string, number>();
    entries.forEach(({ messageKey }, index) => {
      if (messageKey !== undefined && !indices.has(messageKey))
        indices.set(messageKey, index);
    });
    return indices;
  }, [entries]);
  const latest = useRef({ entries, firstIndexByMessage });
  latest.current = { entries, firstIndexByMessage };
  const schedule = useRef<() => void>();
  const hasEntries = entries.length > 0;

  // A breakpoint crossing replaces the list element, and a history reload the
  // transcript.
  useLayoutEffect(() => {
    const list = listRef.current!;
    const bracket = bracketRef.current!;
    // Start at the latest entry, or centred on the bracket if that hides it.
    list.scrollTop = list.scrollHeight;
    // Shown again only by drawing it around entries.
    bracket.hidden = true;
    // An empty task shows the welcome screen instead of a transcript.
    const messages = transcript.current;
    if (!messages) return;
    const inner = messages.querySelector(":scope > .message-list-inner")!;
    // Set from scheduling until the update starts.
    let frame = 0;
    let task = 0;

    // Draws the bracket, returning its span in the list.
    const draw = (): Span | undefined => {
      const { entries, firstIndexByMessage } = latest.current;
      const box = messages.getBoundingClientRect();
      // Absorbs fractional scroll positions, so that a jump to an entry doesn't
      // also enclose its neighbour.
      const view = { top: box.top + 1, bottom: box.bottom - 1 };
      const range =
        selectRange(
          entrySpans(inner, view, entries, firstIndexByMessage),
          view,
        ) ?? firstRenderedEntry(inner, firstIndexByMessage);
      bracket.hidden = !range;
      if (!range) return undefined;
      const first = list.children[range.first] as HTMLElement;
      const last = list.children[range.last] as HTMLElement;
      const top = first.offsetTop;
      const bottom = last.offsetTop + last.offsetHeight;
      bracket.style.top = `${top}px`;
      bracket.style.height = `${bottom - top}px`;
      return { top, bottom };
    };
    const update = () => {
      frame = 0;
      draw();
    };
    // The update waits until the frame has rendered: measuring before layout
    // forces an extra one of rows just coming into view, about 150 ms on far
    // jumps in long conversations.
    schedule.current = () => {
      frame ||= requestAnimationFrame(() => {
        task = window.setTimeout(update);
      });
    };

    const span = draw();
    if (
      span &&
      Math.abs(
        scrollToShow(
          span,
          list.scrollTop,
          list.clientHeight,
          list.scrollHeight,
        ) - list.scrollTop,
      ) >= 1
    )
      list.scrollTop =
        span.top - (list.clientHeight - span.bottom + span.top) / 2;

    const onScroll = () => {
      schedule.current!();
    };
    messages.addEventListener("scroll", onScroll, { passive: true });
    const resizes = new ResizeObserver(onScroll);
    resizes.observe(inner);
    resizes.observe(messages);
    return () => {
      messages.removeEventListener("scroll", onScroll);
      resizes.disconnect();
      cancelAnimationFrame(frame);
      clearTimeout(task);
      schedule.current = undefined;
    };
  }, [mobile, hasEntries]);

  useLayoutEffect(() => {
    schedule.current?.();
  }, [entries]);
}
