import { expect, it } from "vitest";
import { syntheticRow } from "../test-support/usageCapacityRows";
import { lm, type Param } from "./fit";
import { FitRow } from "./fitRow";

it("gives the same fit from pooled and per-day equations", () => {
  const row = new FitRow(
    syntheticRow({ seed: 1, days: 30, changes: [{ at: 15, allowance: 2 }] })
      .days,
  );
  const params: Param[] = [
    { variable: { type: "allowance" }, start: 0 },
    { variable: { type: "kind", kind: 1 }, start: 0 },
    { variable: { type: "kind", kind: 3 }, start: 0 },
    { variable: { type: "allowance" }, start: 15 },
    { variable: { type: "kind", kind: 2 }, start: 22 },
  ];
  const run = (cuts?: number[]) =>
    lm(
      row,
      params,
      row.days.map((_, i) => 1 + (i % 3)),
      new Array<number>(row.cells).fill(0),
      params.map(() => 0),
      60,
      cuts,
    );
  const pooled = run();
  const perDay = run(row.days.map((_, i) => i));

  expect(pooled.cuts).toEqual([0, 15, 22]);
  expect(perDay.cuts).toHaveLength(30);
  pooled.x.forEach((x, i) => {
    expect(perDay.x[i]).toBeCloseTo(x, 8);
  });
  expect(perDay.error / pooled.error).toBeCloseTo(1, 10);
  pooled.hessian.forEach((line, i) => {
    line.forEach((value, j) => {
      expect(perDay.hessian[i]![j]! - value).toBeCloseTo(0, 4);
    });
  });
});
