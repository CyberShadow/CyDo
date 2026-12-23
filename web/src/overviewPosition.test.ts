import { describe, expect, it } from "vitest";
import { scrollToShow, selectRange, type EntrySpan } from "./overviewPosition";

// Spans in conversation order; the index is the position in the list.
function upwards(...spans: [top: number, bottom: number][]): EntrySpan[] {
  return spans
    .map(([top, bottom], index) => ({ index, top, bottom }))
    .reverse();
}

describe("selectRange", () => {
  const view = { top: 1000, bottom: 1400 };

  it("encloses every message on screen", () => {
    expect(
      selectRange(
        upwards(
          [500, 900],
          [1050, 1200],
          [1200, 1300],
          [1300, 1500],
          [1500, 1600],
        ),
        view,
      ),
    ).toEqual({ first: 1, last: 3 });
  });

  it("encloses only a message taller than the view", () => {
    expect(
      selectRange(upwards([300, 500], [500, 1900], [1900, 2000]), view),
    ).toEqual({ first: 1, last: 1 });
  });

  it("encloses the closest preceding entry under a tool run filling the view", () => {
    expect(
      selectRange(upwards([0, 100], [100, 200], [1700, 1800]), view),
    ).toEqual({ first: 1, last: 1 });
  });

  it("ignores tool output under a quarter of the view", () => {
    expect(
      selectRange(upwards([400, 500], [500, 600], [1099, 1200]), view),
    ).toEqual({ first: 2, last: 2 });
  });

  it("encloses one more entry for a quarter of the view of tool output", () => {
    expect(
      selectRange(upwards([400, 500], [500, 600], [1100, 1200]), view),
    ).toEqual({ first: 1, last: 2 });
  });

  it("selects nothing when no entry starts above the bottom edge", () => {
    expect(
      selectRange(upwards([1400, 1500], [1500, 1600]), view),
    ).toBeUndefined();
    expect(selectRange([], view)).toBeUndefined();
  });

  it("encloses a question and its answer sharing a span", () => {
    expect(
      selectRange(upwards([500, 600], [1050, 1300], [1050, 1300]), view),
    ).toEqual({ first: 1, last: 2 });
  });

  it("encloses only the answer of a question and answer above the view", () => {
    expect(selectRange(upwards([500, 700], [500, 700]), view)).toEqual({
      first: 1,
      last: 1,
    });
  });

  it("scales the quarter with a 100px view", () => {
    const short = { top: 1000, bottom: 1100 };
    expect(selectRange(upwards([500, 600], [1024, 1080]), short)).toEqual({
      first: 1,
      last: 1,
    });
    expect(selectRange(upwards([500, 600], [1025, 1080]), short)).toEqual({
      first: 0,
      last: 1,
    });
  });

  it("stays on the visible entries and never moves back while scrolling down", () => {
    const heights = [
      20, 40, 600, 30, 15, 15, 80, 260, 25, 25, 25, 190, 50, 400, 20,
    ];
    // Space above each entry, some of it tool output longer than the view.
    const gaps = [0, 4, 4, 500, 4, 0, 60, 4, 45, 55, 4, 4, 900, 4, 30];
    const entries: [number, number][] = [];
    let end = 0;
    for (const [index, height] of heights.entries()) {
      const top = end + gaps[index]!;
      end = top + height;
      entries.push([top, end]);
    }
    // A question and its answer.
    entries.push([end - 20, end]);
    const height = 200;

    let previous = { first: 0, last: 0 };
    for (let scrolled = 0; scrolled <= end - height; scrolled++) {
      const view = { top: scrolled, bottom: scrolled + height };
      const range = selectRange(upwards(...entries), view)!;
      expect(range).toBeDefined();
      expect(range.first).toBeLessThanOrEqual(range.last);
      expect(range.first).toBeGreaterThanOrEqual(previous.first);
      expect(range.last).toBeGreaterThanOrEqual(previous.last);
      for (const [index, [top, bottom]] of entries.entries()) {
        if (top >= view.bottom || bottom <= view.top) continue;
        expect(index).toBeGreaterThanOrEqual(range.first);
        expect(index).toBeLessThanOrEqual(range.last);
      }
      previous = range;
    }
    expect(previous.last).toBe(entries.length - 1);
  });

  it("stops consuming spans once the range is complete", () => {
    const measured: number[] = [];
    function* spans() {
      for (const span of upwards(
        [0, 100],
        [100, 200],
        [200, 300],
        [300, 400],
        [1100, 1200],
        [1500, 1600],
      )) {
        measured.push(span.index);
        yield span;
      }
    }
    expect(selectRange(spans(), view)).toEqual({ first: 3, last: 4 });
    // Entry 2 is the one that ends the walk.
    expect(measured).toEqual([5, 4, 3, 2]);
  });
});

describe("scrollToShow", () => {
  const show = (top: number, bottom: number, scrollTop: number) =>
    scrollToShow({ top, bottom }, scrollTop, 200, 1000);

  it("stays when the bracket is visible with its context", () => {
    expect(show(300, 350, 200)).toBe(200);
  });

  it("scrolls up to a bracket above, leaving a row of context", () => {
    expect(show(300, 350, 500)).toBe(273);
  });

  it("scrolls down to a bracket below, leaving a row of context", () => {
    expect(show(300, 350, 0)).toBe(177);
  });

  it("shows all of a bracket as tall as the list, from either side", () => {
    expect(show(300, 500, 0)).toBe(300);
    expect(show(300, 500, 800)).toBe(300);
  });

  it("shrinks the context to fit a bracket nearly as tall as the list", () => {
    expect(show(300, 490, 0)).toBe(295);
    expect(show(300, 490, 800)).toBe(295);
    // One pixel on each side still shows the arms.
    expect(show(300, 498, 0)).toBe(299);
    expect(show(300, 498, 800)).toBe(299);
  });

  it("keeps the list filled by a bracket taller than it", () => {
    expect(show(300, 700, 400)).toBe(400);
    expect(show(300, 700, 0)).toBe(300);
    expect(show(300, 700, 800)).toBe(500);
  });

  it("stops at both ends of the list", () => {
    expect(show(6, 30, 500)).toBe(0);
    expect(show(970, 994, 0)).toBe(800);
  });
});
