import { afterEach, describe, expect, it } from "vitest";
import {
  DAY,
  FIRST,
  response,
  syntheticRow,
} from "./test-support/usageCapacityRows";
import {
  changeLabel,
  failedView,
  formatConfidence,
  levelRuns,
  modelName,
  periodOf,
  possibleChangeLabel,
  scaleTop,
  utcOffsets,
  type CapacityView,
  type ShownDay,
} from "./usageCapacityData";
import type {
  CapacitySegment,
  ChangeVariable,
  Range,
} from "./usageCapacity/types";

const zone = process.env.TZ;

afterEach(() => {
  if (zone === undefined) delete process.env.TZ;
  else process.env.TZ = zone;
});

const unix = (iso: string) => Date.parse(iso) / 1000;

describe("utcOffsets", () => {
  it("gives the first offset and each clock change", () => {
    process.env.TZ = "Europe/London";
    expect(
      utcOffsets(unix("2026-01-01T00:00:00Z"), unix("2027-01-01T00:00:00Z")),
    ).toBe(
      [
        `${unix("2026-01-01T00:00:00Z")}:0`,
        `${unix("2026-03-29T01:00:00Z")}:3600`,
        `${unix("2026-10-25T01:00:00Z")}:0`,
      ].join(","),
    );
  });

  it("gives one offset for a zone without clock changes", () => {
    process.env.TZ = "Asia/Kathmandu";
    expect(
      utcOffsets(unix("2026-01-01T00:00:00Z"), unix("2027-01-01T00:00:00Z")),
    ).toBe(`${unix("2026-01-01T00:00:00Z")}:20700`);
  });
});

it.each<[ChangeVariable, number, string]>([
  [{ type: "allowance" }, 2.31, "Allowance ×2.31"],
  [{ type: "tokenKind", kind: "cacheRead" }, 1.8, "Cache read cost ×1.8"],
  [{ type: "model", model: "fable" }, 2, "Fable cost ×2"],
  [
    { type: "cell", model: "opus", kind: "output" },
    0.5,
    "Opus output cost ×0.5",
  ],
])("names a change of %j with its direction", (variable, factor, label) => {
  expect(changeLabel({ at: 0, variable, factor, confidence: 1 })).toBe(label);
});

it.each([
  [1, "over 99.9%"],
  [0.99901, "over 99.9%"],
  [0.999, "99.9%"],
  [0.99899, "99.8%"],
  [0.99259, "99.2%"],
  [0.9901, "99%"],
  [0.99, "99%"],
  [0.98999, "98%"],
  [0.975, "97%"],
  [0.95, "95%"],
])("never rounds a confidence of %s up: %s", (confidence, text) => {
  expect(formatConfidence(confidence)).toBe(text);
});

it.each<[ChangeVariable, string]>([
  [{ type: "allowance" }, "allowance"],
  [{ type: "tokenKind", kind: "cacheWrite" }, "cache write cost"],
  [{ type: "model", model: "fable" }, "Fable cost"],
  [{ type: "cell", model: "opus", kind: "output" }, "Opus output cost"],
])("words a possible change of %j inside a sentence", (variable, subject) => {
  expect(
    possibleChangeLabel({ at: 0, variable, factor: 1.3, confidence: 0.975 }),
  ).toBe(`Possible change: ${subject} ×1.3, 97%`);
});

it("writes families as names and keeps model slugs", () => {
  expect(modelName("sonnet")).toBe("Sonnet");
  expect(modelName("gpt-5.5")).toBe("gpt-5.5");
  expect(modelName("")).toBe("Unknown model");
});

function day(index: number, range: Range = [9, 11]): ShownDay {
  return {
    start: FIRST + index * DAY,
    end: FIRST + (index + 1) * DAY,
    suspect: false,
    origin: "live",
    rise: 5,
    tokens: [
      { model: "opus", input: 1, cacheRead: 0, cacheWrite: 0, output: 0 },
    ],
    averageMix: { value: 10, range },
    raw: { value: 20, range: [19, 21] },
  };
}

function segment(first: number, last: number, value: number): CapacitySegment {
  return {
    start: FIRST + first * DAY,
    end: FIRST + last * DAY,
    averageMix: { value, range: [value - 1, value + 1] },
    raw: { value: 2 * value, range: null },
    costs: [],
  };
}

function fit(days: ShownDay[], segments: CapacitySegment[]): CapacityView {
  return {
    outcome: "fit",
    days: days as Extract<CapacityView, { outcome: "fit" }>["days"],
    segments,
    changes: [],
    possible: null,
    models: ["opus"],
    borrowedFrom: null,
    uncalibrated: false,
  };
}

const spans = (view: CapacityView) =>
  levelRuns(view, "averageMix").map((run) => [
    (run.start - FIRST) / DAY,
    (run.end - FIRST) / DAY,
    run.value,
    run.joinsNext,
  ]);

describe("the level line", () => {
  it("breaks across more than seven days without evidence", () => {
    // Seven empty days after day 0, eight after day 8.
    const view = fit([day(0), day(8), day(17)], [segment(0, 18, 10)]);
    expect(spans(view)).toEqual([
      [0, 9, 10, false],
      [17, 18, 10, false],
    ]);
  });

  it("steps to the next level at a change, unless evidence is far apart", () => {
    const view = fit(
      [day(0), day(1), day(2), day(12), day(13)],
      [segment(0, 2, 10), segment(2, 12, 20), segment(12, 14, 30)],
    );
    expect(spans(view)).toEqual([
      [0, 2, 10, true],
      [2, 3, 20, false],
      [12, 14, 30, false],
    ]);
  });

  it("ignores suspect days as evidence", () => {
    const suspect = { ...day(5), suspect: true };
    const view = fit([day(0), suspect, day(10)], [segment(0, 11, 10)]);
    expect(spans(view)).toHaveLength(2);
  });
});

it.each([
  ["before the first one", 0, 0],
  ["on a start", 5, 1],
  ["in a gap", 3, 0],
  ["after the last one's end", 9, 1],
])(
  "puts a day %s in the period begun by then, or the first",
  (_, at, index) => {
    const segments = [segment(1, 2, 10), segment(5, 7, 20)];
    expect(periodOf(segments, day(at))).toBe(segments[index]);
  },
);

it("scales to certain days and levels, and not to the ranges of the fit", () => {
  const days = [day(0), day(1, [1, 90])];
  const withoutBands = fit(days, [
    {
      ...segment(0, 2, 12),
      averageMix: { value: 12, range: null },
    },
  ]);
  const withBands = fit(days, [
    { ...segment(0, 2, 12), averageMix: { value: 12, range: [2, 80] } },
  ]);
  expect(scaleTop(withoutBands, "averageMix")).toBe(15);
  expect(scaleTop(withBands, "averageMix")).toBe(15);
});

it("keeps the raw daily values of a response whose fit failed", () => {
  const data = response(syntheticRow({ seed: 3, days: 2 }));
  const view = failedView(data);
  expect(view.outcome).toBe("failed");
  expect(view.days).toHaveLength(2);
  const { rise, tokens, raw, averageMix } = view.days[0]!;
  const count = tokens.reduce(
    (sum, t) => sum + t.input + t.cacheRead + t.cacheWrite + t.output,
    0,
  );
  expect(rise).toBe(
    data.row.days[0]!.blocks.reduce((sum, block) => sum + block.rise, 0),
  );
  expect(raw).toEqual({ value: count / 1e6 / rise, range: null });
  expect(averageMix).toBeNull();
});
