import { describe, expect, it } from "vitest";
import type { UsageHistoryResponse } from "./generated/protocol";
import {
  alignUsageSeries,
  assignModelSlots,
  assignUsageSlots,
  comparePlanRows,
  recordedUtilization,
  shortUsageSegments,
  usageSampleIndexAt,
  foldTokenModels,
  stackTokenKinds,
  tokenSeries,
  utilizationPoints,
} from "./usageHistoryData";

it("keeps step endpoints and breaks the line inside an observation gap", () => {
  const points = utilizationPoints(
    [
      { first: 9000, last: 9300, utilization: 40, connectedToPrevious: false },
      { first: 9600, last: 9900, utilization: 50, connectedToPrevious: true },
      {
        first: 13800,
        last: 14100,
        utilization: 60,
        connectedToPrevious: false,
      },
    ],
    9000,
    14400,
  );
  expect(points.filter(([, value]) => value !== null)).toEqual([
    [9000, 40],
    [9300, 40],
    [9600, 50],
    [9900, 50],
    [13800, 60],
    [14100, 60],
  ]);
  const times = points.map(([t]) => t);
  expect(times).toEqual([...new Set(times)].sort((a, b) => a - b));
  const gap = points.filter(([t]) => t > 9900 && t < 13800);
  expect(gap.length).toBeGreaterThan(0);
  expect(gap.every(([, value]) => value === null)).toBe(true);
  expect(points.some(([t, value]) => t <= 9900 && value === null)).toBe(false);
});

const tokenHistory: UsageHistoryResponse = {
  account: "shared-account",
  accounts: ["shared-account"],
  from: 9000,
  to: 9900,
  step: 300,
  rows: [],
  tokens: [
    { model: "model-a", kind: "input", values: [1_000_000, 250_000, 0] },
    { model: "model-a", kind: "output", values: [500_000, 0, 0] },
    { model: "model-a", kind: "reasoning", values: [125_000, 0, 0] },
    { model: "model-b", kind: "output", values: [0, 750_000, 0] },
  ],
};

describe("token series", () => {
  it("shows each model in MTok per bucket without double-counting reasoning", () => {
    const plot = tokenSeries(tokenHistory, "model");
    expect(
      Object.fromEntries(plot.map(({ id, values }) => [id, values])),
    ).toEqual({
      "model-a": [1.5, 0.25, 0],
      "model-b": [0, 0.75, 0],
    });
  });

  it("sums each kind across models and labels reasoning as part of output", () => {
    const plot = tokenSeries(tokenHistory, "kind");
    expect(
      Object.fromEntries(plot.map(({ id, values }) => [id, values])),
    ).toMatchObject({
      input: [1, 0.25, 0],
      output: [0.5, 0.75, 0],
      reasoning: [0.125, 0, 0],
    });
    expect(plot.find(({ id }) => id === "reasoning")?.label).toMatch(
      /of output/i,
    );
  });
});

const models = Array.from({ length: 10 }, (_, i) => ({
  id: `model-${i}`,
  label: `Model ${i}`,
  values: [i, 1],
}));

it("plots the eight highest-usage models and sums the rest into Other", () => {
  const slots = assignModelSlots(new Map(), models);
  expect(foldTokenModels(models, slots)).toEqual([
    ...models
      .slice(2)
      .reverse()
      .map((model, i) => ({ ...model, slot: i + 1 })),
    { id: "", label: "Other", values: [1, 2], slot: 0 },
  ]);
});

it("keeps active model slots and recycles inactive slots after a range change", () => {
  const initial = assignModelSlots(new Map(), models);
  const retained = { ...models[2]!, values: [100, 1] };
  const newcomer = { id: "new", label: "New", values: [99, 99] };
  const slots = assignModelSlots(initial, [retained, newcomer]);
  expect(slots).toEqual(
    new Map([
      [retained.id, 8],
      [newcomer.id, 1],
    ]),
  );
});

it("plots a formerly folded model individually when it is the only active model", () => {
  const initial = assignModelSlots(new Map(), models);
  const model = models[0]!;
  const alone = [model];
  expect(initial.has(model.id)).toBe(false);
  expect(foldTokenModels(alone, assignModelSlots(initial, alone))).toEqual([
    { ...model, slot: 1 },
  ]);
});

it("recycles the slot of a model with no token usage in the new range", () => {
  const initial = assignModelSlots(new Map(), models);
  const empty = { ...models[9]!, values: [0, 0] };
  const active = models.slice(1, 9);
  const next = [empty, ...active];
  const slots = assignModelSlots(initial, next);
  expect(slots.has(empty.id)).toBe(false);
  expect(slots.get(models[1]!.id)).toBe(1);
  expect(foldTokenModels(next, slots).map(({ id }) => id)).toEqual(
    [models[1]!, ...models.slice(2, 9).reverse()].map(({ id }) => id),
  );
});

it("sorts plan rows by the numeric limit in their labels", () => {
  const rows = ["01", "10", "02", "3"].map((limit) => ({
    label: `Claude limit ${limit}`,
  }));

  expect(rows.sort(comparePlanRows).map(({ label }) => label)).toEqual([
    "Claude limit 01",
    "Claude limit 02",
    "Claude limit 3",
    "Claude limit 10",
  ]);
});

it("keeps plan slots beyond eight as rows enter and leave the range", () => {
  const ids = Array.from({ length: 10 }, (_, i) => `plan-${i + 1}`);
  const initial = assignUsageSlots(new Map(), ids);
  expect(initial).toEqual(new Map(ids.map((id, i) => [id, i + 1])));
  expect(assignUsageSlots(initial, [ids[9]!, "new-plan", ids[8]!])).toEqual(
    new Map([
      [ids[9]!, 10],
      ["new-plan", 1],
      [ids[8]!, 9],
    ]),
  );
});

it("stacks both token groupings to the same bucket totals and splits output once", () => {
  const kinds = tokenSeries(tokenHistory, "kind");
  const segments = stackTokenKinds(kinds);
  const modelBars = tokenSeries(tokenHistory, "model");
  const totals = (series: typeof modelBars) =>
    modelBars[0]!.values.map((_, i) =>
      series.reduce((sum, { values }) => sum + values[i]!, 0),
    );

  expect(totals(segments)).toEqual(totals(modelBars));
  expect(segments.find(({ id }) => id === "output")?.values).toEqual([
    0.375, 0.75, 0,
  ]);
  expect(kinds.find(({ id }) => id === "output")?.values).toEqual([
    0.5, 0.75, 0,
  ]);
  expect(
    stackTokenKinds(kinds.filter(({ id }) => id !== "reasoning")).find(
      ({ id }) => id === "output",
    )?.label,
  ).toBe("Output");
});

it("holds utilization until a connected reset-only run begins", () => {
  const runs = [
    { first: 100, last: 160, utilization: 42, connectedToPrevious: false },
    { first: 200, last: 200, resetsAt: 900, connectedToPrevious: true },
    { first: 300, last: 320, utilization: 5, connectedToPrevious: true },
  ];
  expect(utilizationPoints(runs, 0, 400)).toEqual([
    [100, 42],
    [160, 42],
    [200, 42],
    [200.5, null],
    [300, 5],
    [320, 5],
  ]);
});

it("resolves every series at every shared time", () => {
  const points: [number, number | null][] = [
    [2, 10],
    [6, 30],
    [7, null],
    [10, 50],
    [12, 50],
  ];
  const other: [number, number | null][] = [0, 4, 8, 11, 13].map((t) => [t, 1]);
  const { times, values } = alignUsageSeries([points, other], "hold");
  expect(times).toEqual([0, 2, 4, 6, 7, 8, 10, 11, 12, 13]);
  expect(values[0]).toEqual([null, 10, 10, 30, null, null, 50, 50, 50, null]);
  expect(alignUsageSeries([points, other], "interpolate").values[0]).toEqual([
    null,
    10,
    20,
    30,
    null,
    null,
    50,
    50,
    50,
    null,
  ]);
});

it("marks whole segments within one pixel column", () => {
  const samples = [null, 42, 42, null, 15, 20, null, 10];
  expect(shortUsageSegments(samples, (i) => Math.round(i * 0.1))).toEqual([
    1, 2, 7,
  ]);
  expect(
    shortUsageSegments([5, 9, null, 1, 1], (i) => Math.floor(i / 3)),
  ).toEqual([0, 1, 3, 4]);
  expect(shortUsageSegments(samples, (i) => i)).toEqual([7]);
});

it("identifies the sample that supplies the tooltip value", () => {
  const position = (i: number) => i * 2;
  expect(usageSampleIndexAt([73, null, null], 1, position, 2)).toBe(0);
  expect(usageSampleIndexAt([73, null, null], 2, position, 4)).toBeNull();
  expect(usageSampleIndexAt([null, 0], 0, position, 0)).toBe(1);
  expect(usageSampleIndexAt([73, null, 33], 1, position, 2.5)).toBe(2);
  expect(usageSampleIndexAt([73, 0, 33], 1, position, 2.5)).toBe(1);
});

it("lists recorded run endpoints without held or out-of-range points", () => {
  expect(
    recordedUtilization(
      [
        { first: 50, last: 60, utilization: 9, connectedToPrevious: false },
        { first: 100, last: 160, utilization: 42, connectedToPrevious: true },
        { first: 200, last: 200, connectedToPrevious: true },
        { first: 300, last: 300, utilization: 5, connectedToPrevious: true },
      ],
      80,
      400,
    ),
  ).toEqual([
    [100, 42],
    [160, 42],
    [300, 5],
  ]);
});

it("omits a run endpoint clipped to the start of the selected range", () => {
  expect(
    recordedUtilization(
      [{ first: 100, last: 160, utilization: 42, connectedToPrevious: false }],
      100,
      200,
    ),
  ).toEqual([[160, 42]]);
});
