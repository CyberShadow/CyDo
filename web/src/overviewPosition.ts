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

function enclosedSpan([first, last]: readonly [HTMLElement, HTMLElement]) {
  return { top: first.offsetTop, bottom: last.offsetTop + last.offsetHeight };
}

function shownScrollTop(
  list: HTMLElement,
  rows: readonly [HTMLElement, HTMLElement],
) {
  return scrollToShow(
    enclosedSpan(rows),
    list.scrollTop,
    list.clientHeight,
    list.scrollHeight,
  );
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
 * shows, and the list on the bracket. The list stays where it is while the
 * pointer is over it, and after history loads or the list is scrolled off the
 * bracket, until the transcript is scrolled to other entries.
 */
export function useOverviewPosition({
  listRef,
  bracketRef,
  transcript,
  entries,
  historyBusy,
  mobile,
}: {
  listRef: RefObject<HTMLOListElement>;
  bracketRef: RefObject<HTMLLIElement>;
  transcript: RefObject<HTMLElement>;
  entries: readonly ConversationOutlineEntry[];
  historyBusy: boolean;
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
  const latest = useRef({ entries, firstIndexByMessage, historyBusy });
  latest.current = { entries, firstIndexByMessage, historyBusy };
  const schedule = useRef<() => void>();
  // The list rows at the ends of the bracket.
  const enclosed = useRef<readonly [HTMLElement, HTMLElement]>();
  // The list under the pointer, which a breakpoint crossing may have replaced.
  const hovered = useRef<EventTarget | null>(null);
  // Whether the list stays put until the user next scrolls.
  const held = useRef(false);
  const hasEntries = entries.length > 0;

  // A breakpoint crossing replaces the list element, and a history reload the
  // transcript.
  useLayoutEffect(() => {
    const list = listRef.current!;
    const bracket = bracketRef.current!;
    enclosed.current = undefined;
    held.current = latest.current.historyBusy;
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
    let transcriptScrolled = false;

    // Draws the bracket, returning the rows it encloses.
    const draw = () => {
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
      if (!range) {
        enclosed.current = undefined;
        return undefined;
      }
      const first = list.children[range.first] as HTMLElement;
      const last = list.children[range.last] as HTMLElement;
      // New output alone must not resume following.
      if (
        transcriptScrolled &&
        !latest.current.historyBusy &&
        (first !== enclosed.current?.[0] || last !== enclosed.current[1])
      )
        held.current = false;
      enclosed.current = [first, last];
      const { top, bottom } = enclosedSpan(enclosed.current);
      bracket.style.top = `${top}px`;
      bracket.style.height = `${bottom - top}px`;
      return enclosed.current;
    };
    const update = () => {
      frame = 0;
      draw();
      transcriptScrolled = false;
      if (enclosed.current && !held.current && hovered.current !== list)
        list.scrollTop = shownScrollTop(list, enclosed.current);
    };
    // The update waits until the frame has rendered: measuring before layout
    // forces an extra one of rows just coming into view, about 150 ms on far
    // jumps in long conversations.
    schedule.current = () => {
      frame ||= requestAnimationFrame(() => {
        task = window.setTimeout(update);
      });
    };

    const opening = draw();
    if (
      opening &&
      Math.abs(shownScrollTop(list, opening) - list.scrollTop) >= 1
    ) {
      const { top, bottom } = enclosedSpan(opening);
      list.scrollTop = top - (list.clientHeight - bottom + top) / 2;
    }

    const onScroll = () => {
      transcriptScrolled = true;
      schedule.current!();
    };
    messages.addEventListener("scroll", onScroll, { passive: true });
    const resizes = new ResizeObserver(schedule.current);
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

  // Earlier history can widen the bracket, which must not move the list.
  useLayoutEffect(() => {
    if (historyBusy) held.current = true;
  }, [historyBusy]);

  return {
    onPointerEnter: ({ currentTarget }: Event) => {
      hovered.current = currentTarget;
    },
    onPointerLeave: () => {
      hovered.current = null;
    },
    onScroll: () => {
      const list = listRef.current!;
      // Rows just removed say nothing about where the user moved the list.
      if (!enclosed.current?.every((row) => row.isConnected)) return;
      const away =
        Math.abs(shownScrollTop(list, enclosed.current) - list.scrollTop) >= 1;
      // While history loads, the expansion anchor moves the list.
      if (away || !latest.current.historyBusy) held.current = away;
    },
  };
}
