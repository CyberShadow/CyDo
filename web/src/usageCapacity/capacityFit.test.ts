import { describe, expect, it } from "vitest";
import type {
  UsageCapacityDay,
  UsageCapacityResponse,
  UsageCapacityRow,
} from "../generated/protocol";
import {
  DAY,
  FIRST,
  response,
  syntheticRow,
  type Design,
} from "../test-support/usageCapacityRows";
import vectors from "../testing/usage-capacity-vectors.json";
import { fitCapacity } from "./capacityFit";
import {
  fitRow,
  lm,
  openScan,
  standardErrors,
  startFit,
  testFit,
  testRowOf,
  Z80,
  type Param,
  type Variable,
} from "./fit";
import { FitRow, isFitDay, KINDS } from "./fitRow";
import { Scanner } from "./scan";
import type { CapacityResult, CostCell, Range } from "./types";

function complete(data: UsageCapacityResponse) {
  const result = fitCapacity(data).bands();
  if (result.outcome !== "fit") throw new Error("Expected a level");
  return result;
}

function near(actual: number, expected: number, relative: number) {
  expect(Math.abs(actual / expected - 1)).toBeLessThanOrEqual(relative);
}

function nearRange(actual: Range | null, expected: number[]) {
  expect(actual).not.toBeNull();
  near(actual![0], expected[0]!, 0.1);
  near(actual![1], expected[1]!, 0.1);
}

describe("against the Python reference", () => {
  it.each(vectors.map((v) => [v.name, v] as const))(
    "%s",
    (_, { response: data, expected }) => {
      const result = complete(data as UsageCapacityResponse);

      expect(result.models).toEqual(expected.models);
      expect(result.borrowedFrom?.id ?? null).toBe(expected.borrowedFrom);
      expect(result.changes.map((c) => [c.at, c.variable])).toEqual(
        expected.changes.map((c) => [c.at, c.variable]),
      );
      result.changes.forEach((change, i) => {
        near(change.factor, expected.changes[i]!.factor, 0.02);
        nearRange(change.range, expected.changes[i]!.range);
      });
      expect(result.segments.map((s) => s.start)).toEqual(
        expected.segments.map((s) => s.start),
      );
      result.segments.forEach((segment, i) => {
        near(segment.raw!.value, expected.segments[i]!.raw, 0.01);
        nearRange(segment.raw!.range, expected.segments[i]!.rawRange);
        near(segment.averageMix.value, expected.segments[i]!.level, 0.01);
        nearRange(segment.averageMix.range, expected.segments[i]!.range);
      });

      const costs = result.segments.at(-1)!.costs;
      expected.costs.forEach((row, m) => {
        for (const kind of KINDS) {
          const cell: CostCell = costs[m]!.cells[kind];
          const reference = row.cells[kind] as {
            unusable?: string;
            value?: number;
            range?: number[];
          };
          if ("unusable" in cell) {
            expect(cell.unusable).toBe(reference.unusable);
          } else {
            near(cell.value, reference.value!, 0.02);
            nearRange(cell.range, reference.range!);
          }
        }
      });

      const days = result.days.filter((day) => day.averageMix);
      expect(days.map((d) => d.start)).toEqual(
        expected.days.map((d) => d.start),
      );
      days.forEach((day, i) => {
        near(day.raw!.value, expected.days[i]!.raw, 0.01);
        nearRange(day.raw!.range, expected.days[i]!.rawRange);
        near(day.averageMix!.value, expected.days[i]!.value, 0.01);
        nearRange(day.averageMix!.range, expected.days[i]!.range);
      });
    },
  );
});

/** The fit without breaks and the evidence as the first test weighs it. */
function firstTest(
  days: UsageCapacityDay[],
  kindRatios: number[] | null = null,
) {
  const row = new FitRow(days);
  const start = startFit(row, kindRatios);
  const testRow = testRowOf(row, null, start);
  return { row, testRow, fit: testFit(testRow, start) };
}

/** The gain of every break the fit without breaks may get, by the closed form. */
function firstGains(
  days: UsageCapacityDay[],
  kindRatios: number[] | null = null,
) {
  const { row, testRow, fit } = firstTest(days, kindRatios);
  return {
    row,
    gains: openScan(new Scanner(testRow), row, fit)!.gains,
  };
}

/** A variable as the reference names it. */
function named(variable: Variable, models: string[]) {
  switch (variable.type) {
    case "allowance":
      return "allowance";
    case "model":
      return `model ${models[variable.model]}`;
    case "kind":
      return `tokenKind ${KINDS[variable.kind]}`;
    case "cell":
      return `cell ${models[variable.model]} ${KINDS[variable.kind]}`;
  }
}

describe("scan gains against the Python reference", () => {
  it.each(vectors.map((v) => [v.name, v] as const))(
    "%s",
    (_, { response: data, expected }) => {
      const wireDays = (data as UsageCapacityResponse).row.days;
      const fitDays = wireDays.filter(isFitDay);
      const { row, gains } = firstGains(wireDays, expected.kindRatios);

      const actual = new Map(
        gains.map((g) => [
          `${named(g.param.variable, row.models)} @ ${fitDays[g.param.start]!.start}`,
          g.gain,
        ]),
      );
      const reference = new Map(
        expected.gains.map((g) => {
          const { type, model, kind } = g.variable as {
            type: string;
            model?: string;
            kind?: string;
          };
          const name = [type, model, kind].filter(Boolean).join(" ");
          return [`${name} @ ${g.at}`, g.gain] as const;
        }),
      );

      expect([...actual.keys()].sort()).toEqual([...reference.keys()].sort());
      for (const [key, gain] of reference)
        expect(Math.abs(actual.get(key)! - gain), key).toBeLessThan(1e-6);
    },
  );
});

describe("changes", () => {
  const changesOf = (design: Design) => {
    const { result } = fitCapacity(response(syntheticRow(design)));
    if (result.outcome !== "fit") throw new Error("Expected a level");
    return result.changes;
  };

  it("rarely finds one in unchanged histories with 6% day scatter", () => {
    // Day scatter, the log standard deviation of a day's readings against its
    // tokens, is the builder's default of 0.06.
    const withChange = Array.from({ length: 40 }, (_, seed) =>
      changesOf({ seed: 100 + seed, days: 30 }),
    ).filter((changes) => changes.length > 0);

    expect(withChange.length).toBeLessThanOrEqual(2);
  });

  it.each([150, 365])(
    "finds none in unchanged histories of %d days",
    (days) => {
      for (const seed of [1, 2, 3])
        expect(changesOf({ seed, days }), `seed ${seed}`).toEqual([]);
    },
  );

  const dated = (design: Design) =>
    changesOf(design).map((c) => [(c.at - FIRST) / DAY, c.variable.type]);

  it("finds a change 4 days before the end of a year", () => {
    for (const seed of [1, 2, 3])
      expect(
        dated({ seed, days: 365, changes: [{ at: 361, allowance: 2 }] }),
        `seed ${seed}`,
      ).toEqual([[361, "allowance"]]);
  });

  it("finds both edges of a temporary change", () => {
    // 14 days of doubled allowance. Either edge alone leaves the other one as
    // noise, so the test has to allow for both.
    for (const seed of [3, 4, 5])
      expect(
        dated({
          seed,
          days: 200,
          changes: [
            { at: 100, allowance: 2 },
            { at: 114, allowance: 0.5 },
          ],
        }),
        `seed ${seed}`,
      ).toEqual([
        [100, "allowance"],
        [114, "allowance"],
      ]);
  });

  /** A step of the allowance that the test finds, but not overwhelmingly. */
  const barely = {
    seed: 4448,
    days: 30,
    noise: 0.13,
    changes: [{ at: 15, allowance: 1.25 }],
  };

  it("shows each with one minus the p of its step", () => {
    const days = syntheticRow(barely).days;
    const [p] = fitRow(new FitRow(days)).p;
    const [change] = changesOf(barely);

    // The step's p is that of its largest gain, which is not on the date taken.
    // The date's own p would show as 0.991.
    expect(p).toBeGreaterThan(0.001);
    expect(p).toBeLessThan(0.01);
    expect(change!.confidence).toBe(1 - p!);
    expect(change!.confidence).toBeCloseTo(0.995, 3);
  });

  it("takes a significant date over a better-fitting one that is not", () => {
    // The allowance break that fits best, on day 24, is not significant on its
    // own. The one on day 15 is.
    expect(dated(barely)).toEqual([[15, "allowance"]]);
  });

  it("reports a nearly significant one as possible, without a level of its own", () => {
    // An unchanged history, whose second model's cache writes look dearer.
    const { response: data } = vectors.find((v) => v.name === "secondModel")!;
    const result = complete(data as UsageCapacityResponse);

    expect(result.possible).toMatchObject({
      variable: { type: "cell", kind: "cacheWrite" },
    });
    expect(result.possible!.confidence).toBeGreaterThan(0.95);
    expect(result.possible!.confidence).toBeLessThanOrEqual(0.99);
    expect(Number.isFinite(result.possible!.factor)).toBe(true);
    expect(result.changes).toEqual([]);
    expect(result.segments).toHaveLength(1);
  });

  it("judges a nameable one by its own gain when the step's largest is unmeasurable", () => {
    // Fable runs beside Opus for six days and takes nothing from the plan on
    // the first three. No factor can say "free", so its break, by far the
    // step's largest gain, cannot be refitted. The step is significant (p
    // 0.009), but the best break that can be named, which the 10% smaller
    // allowance of the same day gives, is not (p 0.015).
    const row = syntheticRow({
      seed: 4307,
      days: 30,
      changes: [{ at: 15, allowance: 0.9 }],
    });
    const fable = syntheticRow({ seed: 5307, days: 30 });
    for (let day = 12; day < 18; day++)
      row.days[day]!.blocks.forEach((block, i) => {
        const other = fable.days[day]!.blocks;
        const { rise, tokens } = other[i % other.length]!;
        const { input, cacheRead, cacheWrite, output } = tokens[0]!;
        block.tokens.push({
          model: "fable",
          input: 0.3 * input,
          cacheRead: 0.3 * cacheRead,
          cacheWrite: 0.3 * cacheWrite,
          output: 0.3 * output,
        });
        if (day >= 15) block.rise += Math.round(0.3 * rise);
      });
    const result = complete(response(row));

    // By the step's p it would be shown with more than 99%.
    expect(result.possible!.confidence).toBeGreaterThan(0.95);
    expect(result.possible!.confidence).toBeLessThan(0.99);
    expect(result.changes).toEqual([]);
    expect(result.segments).toHaveLength(1);
  });

  it("gives each a factor, and with the bands a finite range", () => {
    let count = 0;
    for (const { name, response: data } of vectors) {
      const fit = fitCapacity(data as UsageCapacityResponse);
      if (fit.result.outcome !== "fit") throw new Error("Expected a level");
      for (const change of fit.result.changes) {
        expect(Number.isFinite(change.factor), name).toBe(true);
        expect(change.range, name).toBeNull();
      }
      for (const change of complete(data as UsageCapacityResponse).changes) {
        count++;
        expect(Number.isFinite(change.factor), name).toBe(true);
        const [low, high] = change.range!;
        expect(Number.isFinite(low) && Number.isFinite(high), name).toBe(true);
        expect(low, name).toBeLessThanOrEqual(high);
      }
    }
    expect(count).toBeGreaterThan(0);
  });

  it("finds and names a doubled allowance", () => {
    for (let seed = 200; seed < 220; seed++) {
      const changes = changesOf({
        seed,
        days: 30,
        changes: [{ at: 15, allowance: 2 }],
      });

      const found = changes.find(
        (c) =>
          c.variable.type === "allowance" &&
          Math.abs(c.at - (FIRST + 15 * DAY)) <= 2 * DAY,
      );
      expect(found, `seed ${seed}`).toBeDefined();
      near(found!.factor, 2, 0.15);
    }
  });

  it("calls a change the allowance when cache reads explain it as well", () => {
    // Nearly all cost is cache reads, so their cost and the allowance are alike.
    const design: Design = {
      seed: 300,
      days: 30,
      volume: { input: 0, cacheRead: 1500, cacheWrite: 1, output: 0.1 },
      spread: 0.05,
      changes: [{ at: 15, costs: { cacheRead: 1.6 } }],
    };
    const fitted = new FitRow(syntheticRow(design).days);
    const weights = fitted.days.map(() => 1);
    const offset = new Array<number>(fitted.cells).fill(0);
    const errorWith = (variable: Param["variable"]) =>
      lm(
        fitted,
        [
          { variable: { type: "allowance" }, start: 0 },
          { variable, start: 15 },
        ],
        weights,
        offset,
        [0, 0],
        60,
      ).error;
    expect(
      Math.abs(
        errorWith({ type: "allowance" }) -
          errorWith({ type: "kind", kind: KINDS.indexOf("cacheRead") }),
      ),
    ).toBeLessThan(6);

    const changes = changesOf(design);
    expect(changes.map((c) => c.variable)).toEqual([{ type: "allowance" }]);
  });
});

/** Every free factor of the returned fit, but the overall scale, is measured. */
function expectMeasured(days: UsageCapacityDay[], label: string) {
  const errors = standardErrors(fitRow(new FitRow(days))).slice(1);
  for (const error of errors) expect(error, label).toBeLessThanOrEqual(0.5);
}

describe("measurability", () => {
  it("holds in the fits of the simulations", () => {
    for (let seed = 100; seed < 140; seed++)
      expectMeasured(syntheticRow({ seed, days: 30 }).days, `seed ${seed}`);
    for (let seed = 200; seed < 220; seed++)
      expectMeasured(
        syntheticRow({ seed, days: 30, changes: [{ at: 15, allowance: 2 }] })
          .days,
        `seed ${seed}`,
      );
  });

  it("holds in the fits of the reference vectors", () => {
    for (const { name, response: data } of vectors) {
      const { row, siblings } = data as UsageCapacityResponse;
      for (const each of [row, ...siblings]) expectMeasured(each.days, name);
    }
  });

  /** A doubled allowance seen through a mix that barely varies, noisily. */
  const faint = (seed: number) =>
    syntheticRow({
      seed,
      days: 18,
      spread: 0.25,
      noise: 0.15,
      changes: [{ at: 9, allowance: 2 }],
    });

  it("holds where a break shifts what can be measured", () => {
    expectMeasured(faint(0).days, "seed 0");
  });

  it("borrows when a break leaves output unmeasured", () => {
    // Seed 1 is the first from 1 up whose own fit accepts a break and drops a
    // cache read or output factor that its starting fit had.
    const row = faint(1);
    const good = syntheticRow({ seed: 17, days: 30, id: "good", ...VARIED });
    const output = { type: "kind", kind: KINDS.indexOf("output") } as const;
    const fitted = new FitRow(row.days);
    const fit = fitRow(fitted);

    expect(fit.breaks).not.toEqual([]);
    expect(startFit(fitted, null).params).toContainEqual({
      variable: output,
      start: 0,
    });
    expect(fit.params).not.toContainEqual({ variable: output, start: 0 });
    for (const theta of fit.theta)
      expect(theta[output.kind]).toBe(theta[fitted.ref]);
    expect(complete(response(row, [good])).borrowedFrom?.id).toBe("good");
  });
});

/**
 * Removes the cache writes, and their share of the rise, from the days not
 * kept. Cache writes cost `factor` times as much from day `at` on.
 */
function dropCacheWrites(
  row: UsageCapacityRow,
  keep: (day: number) => boolean,
  factor: number,
  at: number,
): UsageCapacityRow {
  row.days.forEach((day, i) => {
    if (keep(i)) return;
    for (const block of day.blocks) {
      const tokens = block.tokens[0]!;
      const share = (tokens.cacheWrite / 1e6) * 0.5 * (i >= at ? factor : 1);
      block.rise = Math.max(0, Math.round(block.rise - share));
      tokens.cacheWrite = 0;
    }
  });
  return row;
}

/** Adds the blocks of another row, as used by a second model. */
function withFable(
  row: UsageCapacityRow,
  other: UsageCapacityRow,
): UsageCapacityRow {
  row.days.forEach((day, i) => {
    const added = other.days[i]!.blocks;
    day.blocks.forEach((block, j) => {
      const { rise, tokens } = added[j % added.length]!;
      block.rise += rise;
      block.tokens.push({ ...tokens[0]!, model: "fable" });
    });
  });
  return row;
}

/** Less than the builder's typical day, so a second model stays second. */
const SMALL = { input: 0.25, cacheRead: 150, cacheWrite: 8, output: 1 };

describe("choosing breaks", () => {
  const changes = (design: Design) =>
    complete(response(syntheticRow(design))).changes.map((c) => [
      (c.at - FIRST) / DAY,
      c.variable,
    ]);

  it("dates a change by refitting the best dates", () => {
    const design: Design = {
      seed: 20,
      days: 30,
      noise: 0.13,
      changes: [{ at: 15, allowance: 1.25 }],
    };
    // The closed-form estimate puts the allowance change a day early.
    const [best] = firstGains(syntheticRow(design).days)
      .gains.filter((g) => g.param.variable.type === "allowance")
      .sort((a, b) => b.gain - a.gain);
    expect(best!.param).toEqual({
      variable: { type: "allowance" },
      start: 14,
    });

    expect(changes(design)).toEqual([[15, { type: "allowance" }]]);
  });

  /**
   * A cache read cost change that the allowance explains nearly as well. The
   * cache reads must fit better than the allowance on day 15 for the
   * preference between them to be in question.
   */
  const cacheReadOrAllowance = (seed: number) => {
    const design: Design = {
      seed,
      days: 30,
      spread: 0.3,
      changes: [{ at: 15, costs: { cacheRead: 1.6 } }],
    };
    const { testRow, fit } = firstTest(syntheticRow(design).days);
    const errorWith = (variable: Variable) =>
      lm(
        testRow,
        [...fit.params, { variable, start: 15 }],
        null,
        fit.offset,
        [...fit.x, 0],
        25,
      ).error;
    expect(
      errorWith({ type: "kind", kind: KINDS.indexOf("cacheRead") }),
    ).toBeLessThan(errorWith({ type: "allowance" }));
    return changes(design).map(([, variable]) => variable);
  };

  it("names the narrower variable if it still adds beside the broader one", () => {
    // Beside the allowance break, cache reads have p of about 0.05.
    expect(cacheReadOrAllowance(4)).toEqual([
      { type: "tokenKind", kind: "cacheRead" },
    ]);
  });

  it("keeps the broader variable if the narrower one adds nothing beside it", () => {
    // Beside the allowance break, cache reads have p of about 0.5.
    expect(cacheReadOrAllowance(9)).toEqual([{ type: "allowance" }]);
  });

  it("does not let one variable's evidence name another", () => {
    // Beside the allowance break, the output cost a day earlier has p of about
    // 0.16, but cache reads, which fit better, only 0.24.
    expect(cacheReadOrAllowance(10)).toEqual([{ type: "allowance" }]);
  });

  it("looks for a narrower variable within 3 calendar days", () => {
    const row = syntheticRow({
      seed: 32,
      days: 45,
      spread: 0.3,
      changes: [{ at: 24, costs: { cacheRead: 1.6 } }],
    });
    // Days 26 to 31 are missing as well as 16 to 21, so the cache read break
    // on day 33, which fits better than the allowance break on day 25, is 2
    // fitted days from it but 8 calendar days.
    row.days = row.days.filter(
      (_, day) => !((day >= 16 && day < 22) || (day >= 26 && day < 32)),
    );

    expect(
      complete(response(row)).changes.map((c) => [
        (c.at - FIRST) / DAY,
        c.variable.type,
      ]),
    ).toEqual([[25, "allowance"]]);
  });

  const found = (row: UsageCapacityRow) =>
    complete(response(row)).changes.map((c) => [
      (c.at - FIRST) / DAY,
      c.variable,
    ]);
  const cacheWrite = { type: "tokenKind", kind: "cacheWrite" };
  const allowance = { type: "allowance" };

  it("dates a kind's change only with 3 earlier days that have its tokens", () => {
    const doubled = (earlier: number) =>
      dropCacheWrites(
        syntheticRow({
          seed: 6,
          days: 16,
          spread: 0.65,
          noise: 0.03,
          changes: [{ at: 8, costs: { cacheWrite: 2 } }],
        }),
        (day) => day >= 8 - earlier,
        2,
        8,
      );

    // With only 2, not even the allowance change is significant.
    expect(found(doubled(2))).toEqual([]);
    expect(found(doubled(3))).toEqual([[8, cacheWrite]]);
  });

  it("dates a cell's change only with 3 earlier days that have its tokens", () => {
    const tripled = (earlier: number) => {
      const design = { days: 24, noise: 0.03, spread: 0.8 };
      return withFable(
        syntheticRow({ seed: 2, ...design }),
        dropCacheWrites(
          syntheticRow({
            seed: 1002,
            ...design,
            volume: SMALL,
            changes: [{ at: 10, costs: { cacheWrite: 3 } }],
          }),
          (day) => day >= 10 - earlier,
          3,
          10,
        ),
      );
    };
    const cell = { type: "cell", model: "fable", kind: "cacheWrite" };

    expect(found(tripled(2))).not.toContainEqual([10, cell]);
    expect(found(tripled(3))).toContainEqual([10, cell]);
  });

  it("does not date a change on a day its variable was not used", () => {
    const row = dropCacheWrites(
      syntheticRow({
        seed: 8,
        days: 30,
        spread: 0.9,
        noise: 0.03,
        changes: [{ at: 15, costs: { cacheWrite: 3 } }],
      }),
      (day) => day % 3 === 0,
      3,
      15,
    );

    expect(found(row)).toEqual([[15, cacheWrite]]);
  });

  it("has no size limit on a change", () => {
    const row = syntheticRow({
      seed: 2,
      days: 30,
      volume: { input: 2, cacheRead: 1200, cacheWrite: 40, output: 8 },
      changes: [{ at: 15, allowance: 25 }],
    });

    expect(found(row)).toEqual([[15, allowance]]);
  });

  it("never reports a factor at the solver's bound", () => {
    // A fall to a 3000th is beyond what a log factor of 7 can express.
    const row = syntheticRow({
      seed: 2,
      days: 30,
      volume: { input: 50, cacheRead: 30000, cacheWrite: 1000, output: 200 },
      changes: [{ at: 15, allowance: 1 / 3000 }],
    });
    const { changes: reported } = complete(response(row));

    for (const change of reported)
      expect(Math.abs(Math.log(change.factor))).toBeLessThanOrEqual(7);
    for (const x of fitRow(new FitRow(row.days)).x.slice(1))
      expect(Math.abs(x)).toBeLessThanOrEqual(7);
  });

  it("dates a narrower change only with 4 fitted days on each side", () => {
    const tripled = (after: number) =>
      syntheticRow({
        seed: 1,
        days: 14 + after,
        noise: 0.03,
        spread: 0.9,
        changes: [{ at: 14, costs: { cacheWrite: 3 } }],
      });

    expect(found(tripled(3))).not.toContainEqual([14, cacheWrite]);
    expect(found(tripled(4))).toContainEqual([14, cacheWrite]);
  });

  /** Steps of the plan readings alone, the tokens being the same every day. */
  const stepped = (before: number, after: number) =>
    Array.from({ length: before + after }, (_, i) => {
      const day = syntheticRow({ seed: 11, days: 1 }).days[0]!;
      const tokens = { ...day.blocks[0]!.tokens[0]!, cacheRead: 15e6 };
      return {
        ...day,
        start: FIRST + i * DAY,
        end: FIRST + (i + 1) * DAY,
        blocks: Array.from({ length: 3 }, () => ({
          rise: i < before ? 15 : 3,
          tokens: [tokens],
        })),
      };
    });

  it("needs 4 days on each side of an allowance change", () => {
    const dated = (before: number, after: number) =>
      complete(response({ ...proportional("x"), days: stepped(before, after) }))
        .changes.map((c) => (c.at - FIRST) / DAY)
        .includes(before);

    expect([dated(3, 15), dated(4, 15), dated(15, 3), dated(15, 4)]).toEqual([
      false,
      true,
      false,
      true,
    ]);
  });

  it("stops at 8 breaks", () => {
    const row = syntheticRow({
      seed: 1,
      days: 200,
      changes: Array.from({ length: 9 }, (_, i) => ({
        at: 20 * (i + 1),
        allowance: i % 2 ? 1 / 3 : 3,
      })),
    });

    const result = complete(response(row));
    expect(result.changes).toHaveLength(8);
    expect(result.possible).toBeNull();
  });
});

describe("models", () => {
  it("need 3 days with more than 3% of the tokens for their own factor", () => {
    // Fable has `share` of the tokens on the first `days` of 16 days.
    const models = (days: number, share: number) => {
      const use = (model: string, input: number) => ({
        model,
        input,
        cacheRead: 0,
        cacheWrite: 0,
        output: 0,
      });
      const base = syntheticRow({ seed: 11, days: 16 }).days;
      return new FitRow(
        base.map((day, i) => {
          const own = i < days ? share : 0;
          const tokens = [
            use("opus", 1e6 * (1 - own)),
            use("fable", 1e6 * own),
          ];
          return { ...day, blocks: [{ rise: 10, tokens }] };
        }),
      ).models;
    };

    expect(models(2, 0.04)).toEqual(["opus"]);
    expect(models(3, 0.03)).toEqual(["opus"]);
    expect(models(3, 0.031)).toEqual(["opus", "fable"]);
  });
});

describe("costs of a segment", () => {
  it("are blank for a model not used in it", () => {
    // Fable is first used 12 days after the change, and nothing writes a cache.
    const design = {
      days: 40,
      volume: { input: 0.5, cacheRead: 300, cacheWrite: 0, output: 2 },
      changes: [{ at: 12, allowance: 2 }],
    };
    const row = syntheticRow({ seed: 30, ...design });
    const added = syntheticRow({ seed: 31, ...design });
    for (let day = 24; day < 40; day++)
      row.days[day]!.blocks.forEach((block, i) => {
        const other = added.days[day]!.blocks;
        const { rise, tokens } = other[i % other.length]!;
        block.rise += rise;
        block.tokens.unshift({ ...tokens[0]!, model: "fable" });
      });
    const result = complete(response(row));

    expect(result.changes.map((c) => [c.at, c.variable])).toEqual([
      [FIRST + 12 * DAY, { type: "allowance" }],
    ]);
    const fable = result.segments.map(
      (s) => s.costs.find((c) => c.model === "fable")!.cells,
    );
    expect(fable[0]).toEqual({
      input: { unusable: "noTokensInSegment" },
      cacheRead: { unusable: "noTokensInSegment" },
      cacheWrite: { unusable: "noTokens" },
      output: { unusable: "noTokensInSegment" },
    });
    expect(fable[1]!.cacheRead).toHaveProperty("value");
    expect(fable[1]!.cacheWrite).toEqual({ unusable: "noTokens" });
  });

  it("are blank when their range spans more than 4 times", () => {
    const row = syntheticRow({ seed: 28, days: 5, spread: 0.25, noise: 0.1 });
    const { cells } = complete(response(row)).segments[0]!.costs[0]!;

    // Its range spans 4.4 times.
    expect(cells.output).toEqual({ unusable: "rangeTooWide" });
    expect(cells.cacheRead).toHaveProperty("value");
  });
});

/** Every block has the same mix, so no kind ratio can be told from another. */
function proportional(id: string, scale = 1): UsageCapacityRow {
  const base = syntheticRow({ seed: 21, days: 30, id });
  return {
    ...base,
    days: base.days.map((day, i) => ({
      ...day,
      blocks: day.blocks.map((_, j) => {
        const size = 1 + ((i + j) % 3);
        return {
          rise: 5 * size + ((i + 2 * j) % 2),
          tokens: [
            {
              model: "opus",
              input: 1e6 * size * scale,
              cacheRead: 120e6 * size * scale,
              cacheWrite: 8e6 * size * scale,
              output: 3e6 * size * scale,
            },
          ],
        };
      }),
    })),
  };
}

function rescaled(row: UsageCapacityRow, scale: number): UsageCapacityRow {
  const copy = structuredClone(row);
  for (const day of copy.days)
    for (const block of day.blocks)
      for (const tokens of block.tokens)
        for (const kind of KINDS) tokens[kind] *= scale;
  return copy;
}

describe("indistinguishable factors", () => {
  const good = syntheticRow({ seed: 17, days: 30, id: "good", ...VARIED });

  it("are unmeasurable, so a proportional mix borrows", () => {
    const result = complete(response(proportional("seven_day"), [good]));

    expect(result.borrowedFrom?.id).toBe("good");
    expect(fitRow(new FitRow(proportional("x").days)).params).toEqual([
      { variable: { type: "allowance" }, start: 0 },
    ]);
  });

  it("leave the rest of a group measured once one is dropped", () => {
    // Input moves exactly with cache reads; everything else varies.
    const base = syntheticRow({ seed: 17, days: 30, ...VARIED });
    for (const day of base.days)
      for (const block of day.blocks)
        for (const tokens of block.tokens)
          tokens.input = tokens.cacheRead / 100;
    const fit = fitRow(new FitRow(base.days));

    expect(
      fit.params.map((p) =>
        p.variable.type === "kind" ? KINDS[p.variable.kind] : p.variable.type,
      ),
    ).toEqual(["allowance", "cacheRead", "output"]);
  });

  it("do not make a row a source", () => {
    const target = syntheticRow({
      seed: 16,
      days: 24,
      id: "seven_day",
      ...LOCKSTEP,
    });

    expect(
      complete(response(target, [proportional("flat")])).borrowedFrom,
    ).toBeNull();
    expect(
      complete(response(target, [proportional("flat"), good])).borrowedFrom?.id,
    ).toBe("good");
  });

  it.each([0.01, 100])("decide the same with tokens times %d", (scale) => {
    const targets = [
      proportional("seven_day"),
      syntheticRow({ seed: 16, days: 24, id: "seven_day", ...LOCKSTEP }),
    ];
    const siblings = [proportional("flat"), good];
    for (const target of targets) {
      const plain = complete(response(target, siblings));
      const scaled = complete(
        response(
          rescaled(target, scale),
          siblings.map((row) => rescaled(row, scale)),
        ),
      );
      expect(scaled.borrowedFrom).toEqual(plain.borrowedFrom);
      expect(scaled.changes.map((c) => [c.at, c.variable])).toEqual(
        plain.changes.map((c) => [c.at, c.variable]),
      );
      expect(
        scaled.segments[0]!.costs.map((row) =>
          KINDS.map((kind) => "unusable" in row.cells[kind]),
        ),
      ).toEqual(
        plain.segments[0]!.costs.map((row) =>
          KINDS.map((kind) => "unusable" in row.cells[kind]),
        ),
      );
    }
  });
});

// Kinds that move together leave their ratios unmeasurable.
const LOCKSTEP = { spread: 0.02, noise: 0.03 };
const VARIED = { spread: 0.9, noise: 0.03 };

describe("borrowing kind ratios", () => {
  const target = syntheticRow({
    seed: 16,
    days: 24,
    id: "seven_day",
    ...LOCKSTEP,
  });
  const good = syntheticRow({ seed: 17, days: 30, id: "good", ...VARIED });
  const borrowedFrom = (...siblings: (typeof good)[]) =>
    complete(response(target, siblings)).borrowedFrom?.id ?? null;

  it("keeps the own ratios when both are measurable", () => {
    const own = syntheticRow({ seed: 17, days: 30, ...VARIED });

    expect(complete(response(own, [good])).borrowedFrom).toBeNull();
  });

  it("borrows when they are not", () => {
    expect(complete(response(target, [good])).borrowedFrom).toEqual({
      account: "synthetic",
      id: "good",
      label: "good",
    });
  });

  it("takes the sibling with the smallest error on output", () => {
    const rough = syntheticRow({
      seed: 18,
      days: 30,
      id: "rough",
      spread: 0.7,
      noise: 0.08,
    });

    expect(borrowedFrom(rough)).toBe("rough");
    expect(borrowedFrom(rough, good)).toBe("good");
    expect(borrowedFrom(good, rough)).toBe("good");
  });

  it("rejects a sibling with a kind break", () => {
    const broken = syntheticRow({
      seed: 13,
      days: 34,
      id: "broken",
      spread: 0.9,
      noise: 0.04,
      changes: [{ at: 17, costs: { cacheWrite: 0.5 } }],
    });
    expect(
      complete(response(broken)).changes.map((c) => c.variable.type),
    ).toEqual(["tokenKind"]);

    expect(borrowedFrom(broken)).toBeNull();
    expect(borrowedFrom(broken, good)).toBe("good");
  });

  it("rejects a sibling with a cell break", () => {
    const design = { days: 34, noise: 0.03, spread: 0.9 };
    const broken = withFable(
      syntheticRow({ seed: 1, id: "broken", ...design }),
      syntheticRow({
        seed: 1001,
        ...design,
        volume: SMALL,
        changes: [{ at: 17, costs: { cacheWrite: 0.3 } }],
      }),
    );
    expect(
      complete(response(broken)).changes.map((c) => c.variable.type),
    ).toEqual(["cell"]);

    expect(borrowedFrom(broken)).toBeNull();
    expect(borrowedFrom(broken, good)).toBe("good");
  });

  it("borrows when only the cache read cost cannot be measured", () => {
    // Cache reads move exactly with cache writes; output varies.
    const own = syntheticRow({ seed: 17, days: 30, ...VARIED });
    for (const day of own.days)
      for (const block of day.blocks)
        for (const tokens of block.tokens)
          tokens.cacheRead = tokens.cacheWrite * 30;

    expect(complete(response(own, [good])).borrowedFrom?.id).toBe("good");
  });

  it("holds unmeasurable ratios at exactly 1 with nothing to borrow", () => {
    const short = syntheticRow({ seed: 19, days: 9, id: "short", ...VARIED });
    const lockstep = syntheticRow({
      seed: 20,
      days: 30,
      id: "lockstep",
      ...LOCKSTEP,
    });
    const result = complete(response(target, [short, lockstep]));

    expect(result.borrowedFrom).toBeNull();
    const cells = result.segments[0]!.costs[0]!.cells;
    expect(cells.output).toEqual({ unusable: "notMeasurable" });
    const fitted = new FitRow(target.days);
    const fit = fitRow(fitted);
    for (const theta of fit.theta)
      expect(theta[KINDS.indexOf("output")]).toBe(theta[fitted.ref]);
  });
});

describe("evidence", () => {
  const row = syntheticRow({ seed: 11, days: 30 });
  const withDays = (days: UsageCapacityDay[]) => response({ ...row, days });

  it("is not influenced by suspect days or days without tokens", () => {
    const extra = (at: number, day: Partial<UsageCapacityDay>) => ({
      ...row.days[0]!,
      start: row.days[0]!.start + at * DAY,
      end: row.days[0]!.start + (at + 1) * DAY,
      ...day,
    });
    const noisy = withDays([
      ...row.days,
      extra(30, {
        suspect: true,
        blocks: [{ rise: 90, tokens: row.days[0]!.blocks[0]!.tokens }],
      }),
      extra(31, { blocks: [{ rise: 50, tokens: [] }] }),
    ]);
    const clean = complete(withDays(row.days));
    const result = complete(noisy);

    expect(result.segments).toEqual(clean.segments);
    expect(result.changes).toEqual(clean.changes);
    expect(result.days.slice(0, 30)).toEqual(clean.days);
    expect(result.days[30]!.averageMix).not.toBeNull();
    expect(result.days[31]!.averageMix).toBeNull();
    expect(result.days[31]!.raw).toBeNull();
  });

  it("gives identical ranges every time", () => {
    const fit = fitCapacity(withDays(row.days));

    expect(fit.bands()).toEqual(fit.bands());
    expect(fitCapacity(withDays(row.days)).bands()).toEqual(fit.bands());
  });

  it("is provisional below 10 days with evidence, not calendar days", () => {
    // Every other day: 9 days with evidence span 17 calendar days.
    const spaced = syntheticRow({ seed: 11, days: 20 }).days.filter(
      (_, i) => i % 2 === 0,
    );

    expect(complete(withDays(spaced.slice(0, 9))).segments).toMatchObject([
      { provisional: true },
    ]);
    expect(complete(withDays(spaced)).segments).toMatchObject([
      { provisional: false },
    ]);
  });

  const roundingOnly = (result: CapacityResult) => {
    for (const day of result.days) {
      const spread = Math.exp(Z80 * Math.sqrt(1 / 6 / day.rise ** 2));
      expect(day.raw!.range[1]).toBeCloseTo(day.raw!.value * spread, 10);
    }
  };

  it("widens a day's rounding range with the pieces of its rise", () => {
    const pieces = withDays(
      row.days.slice(0, 9).map((day) => ({ ...day, pieces: 3 })),
    );
    for (const day of complete(pieces).days)
      expect(day.raw!.range[1] / day.raw!.value).toBeCloseTo(
        Math.exp(Z80 * Math.sqrt(3 / 6 / day.rise ** 2)),
        10,
      );
  });

  it("calibrates day ranges only against days of the same segment", () => {
    // Tokens per point are constant within each segment.
    const days = Array.from({ length: 28 }, (_, i) => ({
      ...row.days[i]!,
      blocks: [
        {
          rise: i < 14 ? 40 : 10,
          tokens: [{ ...row.days[0]!.blocks[0]!.tokens[0]! }],
        },
      ],
    }));
    const result = complete(withDays(days));

    expect(result.changes).toHaveLength(1);
    expect(result.uncalibrated).toBe(false);
    roundingOnly(result);
  });

  it("compares days at most 3 days apart", () => {
    const spaced = (gap: number) =>
      withDays(
        row.days.slice(0, 16).map((day, i) => ({
          ...day,
          start: row.days[0]!.start + i * gap * DAY,
          end: row.days[0]!.start + (i * gap + 1) * DAY,
        })),
      );

    expect(complete(spaced(3)).uncalibrated).toBe(false);
    expect(complete(spaced(4)).uncalibrated).toBe(true);
  });

  it("has no level below 4 days with evidence", () => {
    const three = fitCapacity(withDays(row.days.slice(0, 3))).bands();

    expect(three.outcome).toBe("notEnoughData");
    expect(three.uncalibrated).toBe(true);
    expect(three.days.map((d) => d.averageMix)).toEqual([null, null, null]);
    roundingOnly(three);
    expect(fitCapacity(withDays(row.days.slice(0, 4))).result.outcome).toBe(
      "fit",
    );
  });

  it("has no level below 10 points of rise", () => {
    const rising = (rise: number) =>
      withDays(
        row.days.slice(0, 4).map((day, i) => ({
          ...day,
          blocks: [{ rise: i ? 2 : rise, tokens: day.blocks[0]!.tokens }],
        })),
      );

    expect(fitCapacity(rising(3)).result.outcome).toBe("notEnoughData");
    expect(fitCapacity(rising(4)).result.outcome).toBe("fit");
  });

  it("is uncalibrated with fewer than 10 comparable days", () => {
    // Ten days with evidence, the last one with no neighbour within 3 days.
    const ten = row.days.slice(0, 10);
    const apart = {
      ...ten[9]!,
      start: ten[9]!.start + 8 * DAY,
      end: ten[9]!.end + 8 * DAY,
    };
    const few = complete(withDays([...ten.slice(0, 9), apart]));

    expect(few.segments).toHaveLength(1);
    expect(few.uncalibrated).toBe(true);
    roundingOnly(few);
    expect(complete(withDays(ten)).uncalibrated).toBe(false);
  });

  it("has nothing to fit for a row without days", () => {
    expect(fitCapacity(withDays([])).bands()).toEqual({
      outcome: "notEnoughData",
      days: [],
      uncalibrated: true,
    });
  });

  it("gives each segment its raw tokens per point, with a range", () => {
    const changed = syntheticRow({
      seed: 200,
      days: 30,
      changes: [{ at: 15, allowance: 2 }],
    });
    const result = complete(response(changed));
    expect(result.changes).toHaveLength(1);

    const perPoint = (from: number, to: number) => {
      let tokens = 0;
      let rise = 0;
      for (const day of result.days.slice(from, to)) {
        for (const kind of KINDS) tokens += day.tokens[0]![kind] / 1e6;
        rise += day.rise;
      }
      return tokens / rise;
    };
    const [before, after] = result.segments;
    for (const [segment, value] of [
      [before!, perPoint(0, 15)],
      [after!, perPoint(15, 30)],
    ] as const) {
      expect(segment.raw!.value).toBeCloseTo(value, 10);
      const [low, high] = segment.raw!.range!;
      expect(low).toBeLessThan(value);
      expect(high).toBeGreaterThan(value);
      expect(high / low).toBeLessThan(1.5);
    }
  });

  it("has no raw level for a segment without any rise", () => {
    // This covers finite numbers for a null raw level, not whether the
    // stretch without rise is detected.
    const changed = syntheticRow({
      seed: 503,
      days: 30,
      spread: 0.9,
      noise: 0.03,
      changes: [{ at: 15, costs: { cacheRead: 7 } }],
    });
    for (const day of changed.days.slice(10, 15))
      for (const block of day.blocks) block.rise = 0;
    const result = complete(response(changed));

    expect(result.segments.map((s) => s.raw === null)).toContain(true);
    const numbers: number[] = [];
    JSON.stringify(result, (_, value: unknown) => {
      if (typeof value === "number") numbers.push(value);
      return value;
    });
    expect(numbers.every(Number.isFinite)).toBe(true);
  });

  it("values suspect days with the costs in force on their date", () => {
    const data = structuredClone(
      vectors.find((v) => v.name === "cacheWriteHalved")!.response,
    ) as UsageCapacityResponse;
    // The three days before the change.
    for (const day of data.row.days.slice(14, 17)) day.suspect = true;
    const result = complete(data);
    expect(result.changes.map((c) => c.at)).toEqual([data.row.days[17]!.start]);

    const day = result.days[16]!;
    const [before] = result.segments;
    let work = 0;
    for (const kind of KINDS) {
      const cell = before!.costs[0]!.cells[kind];
      const count = day.tokens[0]![kind];
      if ("value" in cell) work += count / 1e6 / cell.value;
      else expect(count).toBe(0);
    }
    expect(day.averageMix!.value).toBeCloseTo(
      (work * before!.averageMix.value) / day.rise,
      10,
    );
  });
});
