import { vi } from "vitest";

// jsdom holds one range. Let it handle the active range's DOM operations and
// supply the additional ranges separately. Keep insertion order so callers
// must determine document order from the range boundaries.
export function mockMultiRangeSelection() {
  const active = window.getSelection()!;
  const inactive: Range[] = [];
  let direction: Selection["direction"] = "none";

  function updateDirection() {
    const range = active.getRangeAt(0);
    direction = range.collapsed
      ? "none"
      : active.anchorNode === range.startContainer &&
          active.anchorOffset === range.startOffset
        ? "forward"
        : "backward";
  }

  const selection = {
    get rangeCount() {
      return inactive.length + active.rangeCount;
    },
    get anchorNode() {
      return active.anchorNode;
    },
    get anchorOffset() {
      return active.anchorOffset;
    },
    get focusNode() {
      return active.focusNode;
    },
    get focusOffset() {
      return active.focusOffset;
    },
    get direction() {
      return direction;
    },
    get isCollapsed() {
      return inactive.length === 0 && active.isCollapsed;
    },
    getRangeAt(index: number) {
      return index < inactive.length
        ? inactive[index]!
        : active.getRangeAt(index - inactive.length);
    },
    addRange(range: Range) {
      if (active.rangeCount) inactive.push(active.getRangeAt(0));
      active.removeAllRanges();
      active.addRange(range);
      // Firefox retains the selection direction when adding a collapsed range.
      if (!range.collapsed) direction = "forward";
    },
    removeAllRanges() {
      inactive.length = 0;
      active.removeAllRanges();
      direction = "none";
    },
    extend(node: Node, offset: number) {
      active.extend(node, offset);
      updateDirection();
    },
    setBaseAndExtent(
      anchorNode: Node,
      anchorOffset: number,
      focusNode: Node,
      focusOffset: number,
    ) {
      selection.removeAllRanges();
      active.setBaseAndExtent(anchorNode, anchorOffset, focusNode, focusOffset);
      updateDirection();
    },
    toString() {
      return [...inactive, active.toString()].join("");
    },
  } satisfies Partial<Selection>;

  const spy = vi
    .spyOn(window, "getSelection")
    .mockReturnValue(selection as Selection);

  return {
    selection,
    markDirectionless() {
      // Gecko's gesture flags can leave a noncollapsed selection directionless.
      direction = "none";
    },
    restore() {
      selection.removeAllRanges();
      spy.mockRestore();
    },
  };
}
