// Assume the list has no horizontal scrollbar and use its vertical bounds.
// A marked row must overlap the scrollport vertically and survive the commit.
// Chromium can clamp an oldest-first list before anchoring when its scroll
// range contracts, shifting rows even with a visible selection. With the
// selection off screen, removing the browser's own anchor can also shift the
// viewed rows. Leave row positioning in both cases to the browser.
function activeRow(list: HTMLElement): HTMLElement | null {
  return list.querySelector(":scope > .active");
}

function visibleExtent(rect: DOMRect, port: DOMRect) {
  return Math.max(
    0,
    Math.min(rect.bottom, port.bottom) - Math.max(rect.top, port.top),
  );
}

// Select the browser's eligible anchor before Preact mutates the rows, and
// record how much of the incoming selection must remain visible after layout.
export function captureSidebarScroll(
  list: HTMLElement | null,
  activeTaskId: string | null,
  automaticSelection: boolean,
  rendered: ReadonlySet<string | null>,
): number {
  if (!list) return Infinity;
  const active = activeRow(list);
  const activeId = active?.getAttribute("data-tid") ?? null;
  const selectionChanged = activeId !== activeTaskId;
  const incoming = !selectionChanged
    ? active
    : list.querySelector(
        activeTaskId === null
          ? ":scope > .sidebar-new-task"
          : `:scope > [data-tid="${CSS.escape(activeTaskId)}"]`,
      );
  const port = list.getBoundingClientRect();
  // Ignore contact at the edge and fractional DOMRect noise.
  const tolerance = 0.501 / window.devicePixelRatio;
  const onScreenExtent = (row: Element | null) =>
    row ? visibleExtent(row.getBoundingClientRect(), port) : 0;
  const oldExtent = onScreenExtent(active);
  const incomingExtent =
    incoming === active ? oldExtent : onScreenExtent(incoming);
  const activeVisible = oldExtent > tolerance;
  const activeEligible = activeVisible && rendered.has(activeId);
  const incomingEligible =
    incomingExtent > tolerance && rendered.has(activeTaskId);
  const manualChange = selectionChanged && !automaticSelection;
  // Keep the marker on the chosen DOM element through the diff. A visible
  // manual target takes priority so collapsing the old run keeps it in place.
  const anchor = list.querySelector(":scope > [data-scroll-anchor]");
  const nextAnchor =
    activeEligible && !(manualChange && incomingEligible)
      ? active
      : incomingEligible
        ? incoming
        : null;
  if (anchor !== nextAnchor) {
    anchor?.removeAttribute("data-scroll-anchor");
    nextAnchor?.setAttribute("data-scroll-anchor", "");
  }
  return !active || manualChange || (selectionChanged && activeVisible)
    ? Infinity
    : incomingExtent;
}

export function revealSidebarSelection(
  list: HTMLElement,
  minExtent: number,
): void {
  if (minExtent === 0) return;
  const active = activeRow(list);
  if (!active) return;
  const port = list.getBoundingClientRect();
  const rect = active.getBoundingClientRect();
  const wanted = Math.min(minExtent, rect.height, port.height);
  if (wanted - visibleExtent(rect, port) <= 1 / window.devicePixelRatio) return;
  const delta =
    rect.top < port.top
      ? rect.bottom - port.top - wanted
      : rect.top - port.bottom + wanted;
  list.scrollTop += delta;
}
