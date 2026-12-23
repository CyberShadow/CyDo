import { expect, it } from "vitest";
import { DAY, FIRST } from "./test-support/usageCapacityRows";
import type { CapacityView, ShownDay } from "./usageCapacityData";
import { drawCapacityMarks } from "./usageCapacityMarks";
import type {
  CapacityDay,
  CapacitySegment,
  ChangeVariable,
} from "./usageCapacity/types";

type Call =
  | {
      op: "line";
      from: number[];
      to: number[];
      dash: number[];
      alpha: number;
    }
  | { op: "rect"; rect: number[]; fill: unknown }
  | {
      op: "text";
      text: string;
      at: number[];
      maxWidth: number;
      fill: unknown;
      alpha: number;
    };

/** A canvas that records lines, filled rectangles and texts. */
function recorder() {
  const calls: Call[] = [];
  let dash: number[] = [];
  let from: number[] = [];
  let to: number[] = [];
  const gradient = { stops: 0, addColorStop: () => void gradient.stops++ };
  const ctx = {
    fillStyle: "" as unknown,
    globalAlpha: 1,
    save() {},
    restore() {},
    clip() {},
    rect() {},
    beginPath() {},
    setLineDash: (pattern: number[]) => (dash = pattern),
    moveTo: (x: number, y: number) => (from = [x, y]),
    lineTo: (x: number, y: number) => (to = [x, y]),
    stroke: () =>
      calls.push({ op: "line", from, to, dash, alpha: ctx.globalAlpha }),
    fillRect: (...rect: number[]) =>
      calls.push({ op: "rect", rect, fill: ctx.fillStyle }),
    fillText: (text: string, x: number, y: number, maxWidth: number) =>
      calls.push({
        op: "text",
        text,
        at: [x, y],
        maxWidth,
        fill: ctx.fillStyle,
        alpha: ctx.globalAlpha,
      }),
    measureText: (text: string) => ({ width: 6 * text.length }),
    createLinearGradient: () => gradient,
  };
  return { ctx, calls, gradient };
}

function day(index: number, extra: Partial<ShownDay> = {}): ShownDay {
  return {
    start: FIRST + index * DAY,
    end: FIRST + (index + 1) * DAY,
    suspect: false,
    origin: "live",
    rise: 5,
    tokens: [
      { model: "opus", input: 1, cacheRead: 0, cacheWrite: 0, output: 0 },
    ],
    averageMix: { value: 10, range: [9, 11] },
    raw: { value: 20, range: [19, 21] },
    ...extra,
  };
}

function segment(
  first: number,
  last: number,
  value: number,
  range: [number, number] | null,
): CapacitySegment {
  return {
    start: FIRST + first * DAY,
    end: FIRST + last * DAY,
    averageMix: { value, range },
    raw: null,
    costs: [],
  };
}

/** A day is 100 pixels wide and a unit of value one pixel tall. */
function draw(view: CapacityView, plot = { left: 0, width: 1000 }) {
  const canvas = recorder();
  drawCapacityMarks(
    {
      ctx: canvas.ctx as unknown as CanvasRenderingContext2D,
      x: (time) => plot.left + ((time - FIRST) / DAY) * 100,
      y: (value) => 200 - value,
      ceiling: 200,
      ...plot,
      top: 0,
      height: 200,
      ratio: 1,
    },
    view,
    "averageMix",
    {
      text: "#eeeeee",
      dim: "#888888",
      surface: "#111111",
      day: "#338ced",
      font: "sans",
    },
  );
  return canvas;
}

const lines = (calls: Call[]) => calls.filter((c) => c.op === "line");

const days = [day(0), day(1), day(2, { suspect: true }), day(3), day(4)];
const view = (range: [number, number] | null): CapacityView => ({
  outcome: "fit",
  days: days as CapacityDay[],
  segments: [segment(0, 3, 10, range), segment(3, 5, 30, range)],
  changes: [
    {
      at: FIRST + 3 * DAY,
      variable: { type: "allowance" },
      factor: 3,
      confidence: 1,
      range: null,
    },
  ],
  possible: null,
  models: ["opus"],
  borrowedFrom: null,
  uncalibrated: false,
});

it("draws a gradient per day and a cross instead for a suspect day", () => {
  const { calls, gradient } = draw(view(null));
  const gradients = calls.filter((c) => c.op === "rect" && c.fill === gradient);
  expect(gradients).toHaveLength(4);
  const crosses = lines(calls).filter(
    (c) => c.from[0] !== c.to[0] && c.from[1] !== c.to[1],
  );
  // Both strokes are centred on day 2 at its value.
  expect(crosses.map((c) => [c.from, c.to])).toEqual([
    [
      [246.5, 186.5],
      [253.5, 193.5],
    ],
    [
      [253.5, 186.5],
      [246.5, 193.5],
    ],
  ]);
});

it("draws the level solid", () => {
  const level = (value: number) =>
    lines(draw(view(null)).calls).filter(
      (c) => c.from[1] === 200 - value && c.to[1] === 200 - value,
    );
  expect(level(10).map((c) => c.dash)).toEqual([[]]);
  expect(level(30).map((c) => c.dash)).toEqual([[]]);
});

it("marks a change with a dashed line and its label", () => {
  const { calls } = draw(view(null));
  expect(calls.filter((c) => c.op === "text")).toEqual([
    {
      op: "text",
      text: "Allowance ×3",
      at: [305, 3],
      maxWidth: 72,
      fill: "#eeeeee",
      alpha: 1,
    },
  ]);
  expect(lines(calls)).toContainEqual({
    op: "line",
    from: [300, 0],
    to: [300, 200],
    dash: [4, 4],
    alpha: 1,
  });
});

it("marks a possible change with a lighter line and its label, in order of time", () => {
  const capacity = view(null);
  if (capacity.outcome !== "fit") throw new Error("Expected a level");
  capacity.possible = {
    at: FIRST + 1 * DAY,
    variable: { type: "allowance" },
    factor: 1.3,
    confidence: 0.975,
  };
  const { calls } = draw(capacity);

  const dashed = lines(calls).filter((c) => c.dash.join() === "4,4");
  expect(dashed.map((c) => [c.from[0], c.alpha])).toEqual([
    [100, 0.5],
    [300, 1],
  ]);
  const texts = calls.filter((c) => c.op === "text");
  expect(texts.map((c) => [c.text, c.fill])).toEqual([
    ["Possible change: allowance ×1.3, 97%", "#888888"],
    ["Allowance ×3", "#eeeeee"],
  ]);
  // The faint line leaves the labels at full strength.
  expect(texts.map((c) => c.alpha)).toEqual([1, 1]);
});

it("does not split the level at a possible change", () => {
  const capacity = view(null);
  if (capacity.outcome !== "fit") throw new Error("Expected a level");
  const level = (of: CapacityView) =>
    lines(draw(of).calls).filter((c) => c.from[1] === c.to[1]);
  const without = level(capacity);

  expect(
    level({
      ...capacity,
      possible: {
        at: FIRST + 1 * DAY,
        variable: { type: "allowance" },
        factor: 1.3,
        confidence: 0.975,
      },
    }),
  ).toEqual(without);
});

it("draws the band of the level only once it has a range", () => {
  const bands = (calls: Call[]) =>
    calls.filter((c) => c.op === "rect" && c.fill === "#eeeeee");
  expect(bands(draw(view(null)).calls)).toEqual([]);
  expect(bands(draw(view([8, 12])).calls)).toHaveLength(2);
});

it("draws the raw values of a failed fit as points without level or label", () => {
  const { calls } = draw({
    outcome: "failed",
    days: [day(0, { averageMix: { value: 40, range: null } })],
  });
  expect(calls).toEqual([
    { op: "rect", rect: [47.5, 157.5, 5, 5], fill: "#338ced" },
  ]);
});

/** The boxes of the labels of changes on the given days. */
function labelBoxes(
  changes: [day: number, variable: ChangeVariable][],
  plot?: { left: number; width: number },
) {
  const capacity = view(null);
  if (capacity.outcome !== "fit") throw new Error("Expected a level");
  capacity.changes = changes.map(([day, variable]) => ({
    at: FIRST + day * DAY,
    variable,
    factor: 0.11,
    confidence: 1,
    range: null,
  }));
  return draw(capacity, plot).calls.flatMap((call) =>
    call.op === "text"
      ? [
          {
            left: call.at[0]!,
            right: call.at[0]! + Math.min(6 * call.text.length, call.maxWidth),
            top: call.at[1]!,
          },
        ]
      : [],
  );
}

type Box = ReturnType<typeof labelBoxes>[number];

const overlapping = (boxes: Box[]) =>
  boxes.filter((a, i) =>
    boxes.some(
      (b, j) =>
        i !== j &&
        a.left < b.right &&
        b.left < a.right &&
        Math.abs(a.top - b.top) < 15,
    ),
  );

const long: ChangeVariable = { type: "tokenKind", kind: "cacheRead" };
const short: ChangeVariable = { type: "allowance" };

it.each<[string, [number, ChangeVariable][]]>([
  [
    "a third one clear of the second only",
    [
      [1, long],
      [1.1, short],
      [2.2, short],
    ],
  ],
  [
    "one flipped left over the first of a row, clear of its last",
    [
      [7, long],
      [9, short],
      [9, long],
    ],
  ],
  [
    "one flipped left over those before it",
    [
      [7.6, long],
      [8.4, long],
      [9.6, long],
    ],
  ],
])("never draws change labels over one another: %s", (_, changes) => {
  const boxes = labelBoxes(changes);
  expect(boxes).toHaveLength(3);
  expect(overlapping(boxes)).toEqual([]);
});

it("keeps a label that fits inside a narrow plot", () => {
  const plot = { left: 64, width: 204 };
  // Too wide for the right of its line, and for the left of it.
  const [box] = labelBoxes([[1, long]], plot);
  expect(box!.left).toBeGreaterThanOrEqual(plot.left);
  expect(box!.right).toBeLessThanOrEqual(plot.left + plot.width);
});

it("condenses a label wider than the plot into it", () => {
  const plot = { left: 64, width: 204 };
  const cell: ChangeVariable = {
    type: "cell",
    model: "gpt-5.3-codex-spark",
    kind: "cacheWrite",
  };
  const [box] = labelBoxes([[1, cell]], plot);
  expect(box).toMatchObject({ left: plot.left, right: plot.left + plot.width });
});

/** What is drawn for one day of this value, on a plot reaching 200. */
function marksOfDay(value: number) {
  const { calls, gradient } = draw({
    outcome: "failed",
    days: [
      day(0, { averageMix: { value, range: [value / 1.1, value * 1.1] } }),
    ],
  });
  return {
    gradient,
    rects: calls.filter((c) => c.op === "rect"),
  };
}

// The range's log spread puts the gradient's lower end at about value / 1.21.
it("draws a whole point at the top edge for a day wholly above the scale", () => {
  const { rects } = marksOfDay(250);
  expect(rects).toEqual([
    { op: "rect", rect: [47.5, 0, 5, 5], fill: "#338ced" },
  ]);
});

it("draws the gradient of a day whose lower end is on the scale", () => {
  const { rects, gradient } = marksOfDay(240);
  expect(rects.map((c) => c.fill)).toEqual([gradient]);
});
