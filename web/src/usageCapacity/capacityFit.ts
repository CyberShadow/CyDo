/**
 * Fits the evidence of a plan limit: the level of work per 1% of the limit, the
 * changes of it, a value per day and their 80% ranges.
 */
import type {
  UsageCapacityDay,
  UsageCapacityResponse,
  UsageCapacityRow,
  UsageCapacityTokens,
} from "../generated/protocol";
import {
  calibrate,
  fitRow,
  lm,
  sameVariable,
  standardErrors,
  stretchOf,
  thetaAt,
  Z80,
  type Fit,
  type GreedyFit,
  type Variable,
} from "./fit";
import {
  FitRow,
  isFitDay,
  KINDS,
  dayTokenCount,
  type TokenKind,
} from "./fitRow";
import { dot } from "./linalg";
import type {
  CapacityDay,
  CapacityResult,
  CapacitySegment,
  ChangeVariable,
  CostCell,
  DayValue,
  Range,
} from "./types";

/** Below this many fitted days or points of rise there is no level. */
const MIN_FIT_DAYS = 4;
const MIN_RISE = 10;
/** A segment with fewer fitted days is provisional. */
const SETTLED_DAYS = 10;
/** Fewer days with comparable neighbours cannot calibrate the day ranges. */
const MIN_COMPARABLE = 10;
/** Kind ratios are only borrowed from a row with this many fitted days. */
const MIN_SOURCE_DAYS = 10;
/** A cost whose range spans more than this factor is not shown. */
const MAX_COST_SPAN = 4;
const RESAMPLES = 200;
const SEED = 4;

const CACHE_READ = KINDS.indexOf("cacheRead");
const OUTPUT = KINDS.indexOf("output");

interface Source {
  row: FitRow;
  fit: GreedyFit;
  wire: UsageCapacityRow;
}

/** The base kind ratios a fit measured, as log cost relative to its reference. */
function kindRatios(fit: Fit): number[] {
  const ratios = KINDS.map(() => 0);
  fit.params.forEach((p, i) => {
    if (p.variable.type === "kind" && p.start === 0)
      ratios[p.variable.kind] = fit.x[i]!;
  });
  return ratios;
}

function baseIndex(fit: Fit, variable: Variable): number {
  return fit.params.findIndex(
    (p) => p.start === 0 && sameVariable(p.variable, variable),
  );
}

function measuresCacheReadAndOutput(fit: Fit): boolean {
  return [CACHE_READ, OUTPUT].every(
    (kind) => baseIndex(fit, { type: "kind", kind }) >= 0,
  );
}

/** The sibling that measures the output cost best, if any qualifies. */
function borrowSource(siblings: UsageCapacityRow[]): Source | null {
  let best: { source: Source; error: number } | null = null;
  for (const wire of siblings) {
    if (wire.days.filter(isFitDay).length < MIN_SOURCE_DAYS) continue;
    const row = new FitRow(wire.days);
    const fit = fitRow(row);
    if (!measuresCacheReadAndOutput(fit)) continue;
    if (
      fit.breaks.some(
        (b) => b.variable.type === "kind" || b.variable.type === "cell",
      )
    )
      continue;
    const error =
      standardErrors(fit)[baseIndex(fit, { type: "kind", kind: OUTPUT })]!;
    if (!best || error < best.error)
      best = { source: { row, fit, wire }, error };
  }
  return best?.source ?? null;
}

/** A day of the response with its rise and tokens summed. */
function summarize(day: UsageCapacityDay) {
  let rise = 0;
  const byModel = new Map<string, UsageCapacityTokens>();
  for (const block of day.blocks) {
    rise += block.rise;
    for (const tokens of block.tokens) {
      const total = byModel.get(tokens.model);
      if (total) for (const kind of KINDS) total[kind] += tokens[kind];
      else byModel.set(tokens.model, { ...tokens });
    }
  }
  return { rise, tokens: [...byModel.values()] };
}

interface Point {
  /** Index into the response days. */
  day: number;
  calendarDay: number;
  segment: number;
  rise: number;
  pieces: number;
  suspect: boolean;
  value: number;
}

/**
 * Day values with their ranges: rounding of the rise, plus the smallest scatter
 * for which 80% of day ranges contain the level of the days around. Suspect
 * days get a range but calibrate nothing.
 */
function dayRanges(points: Point[]): {
  values: Map<number, DayValue>;
  uncalibrated: boolean;
} {
  const rounding = (p: Point) => p.pieces / 6 / p.rise ** 2;
  const errors: number[] = [];
  const own: number[] = [];
  const clean = points.filter((p) => !p.suspect);
  for (const p of clean) {
    let rise = 0;
    let work = 0;
    for (const other of clean) {
      if (
        other === p ||
        other.segment !== p.segment ||
        Math.abs(other.calendarDay - p.calendarDay) > 3
      )
        continue;
      rise += other.rise;
      work += other.value * other.rise;
    }
    if (rise < 10) continue;
    errors.push(Math.log(p.value / (work / rise)));
    own.push(rounding(p));
  }
  const uncalibrated = errors.length < MIN_COMPARABLE;
  const scatter = uncalibrated ? 0 : calibrate(errors, own);
  return {
    uncalibrated,
    values: new Map(
      points.flatMap((p): [number, DayValue][] => {
        const spread = Math.exp(Z80 * Math.sqrt(rounding(p) + scatter ** 2));
        const high = p.value * spread;
        // A minute rise has no finite range, and so no value.
        return Number.isFinite(high)
          ? [[p.day, { value: p.value, range: [p.value / spread, high] }]]
          : [];
      }),
    ),
  };
}

function notEnoughData(wireDays: UsageCapacityDay[]): CapacityResult {
  const summaries = wireDays.map(summarize);
  const points = wireDays.flatMap((day, i): Point[] => {
    const { rise } = summaries[i]!;
    const tokens = dayTokenCount(day);
    return rise > 0 && tokens > 0
      ? [
          {
            day: i,
            calendarDay: Math.round((day.start - wireDays[0]!.start) / 86400),
            segment: 0,
            rise,
            pieces: day.pieces,
            suspect: day.suspect,
            value: tokens / 1e6 / rise,
          },
        ]
      : [];
  });
  const { values } = dayRanges(points);
  return {
    outcome: "notEnoughData",
    uncalibrated: true,
    days: wireDays.map((day, i) => ({
      start: day.start,
      end: day.end,
      suspect: day.suspect,
      origin: day.origin,
      rise: summaries[i]!.rise,
      tokens: summaries[i]!.tokens,
      averageMix: null,
      raw: values.get(i) ?? null,
    })),
  };
}

/** A small seeded generator (mulberry32), so ranges do not flicker. */
function generator(seed: number): () => number {
  let state = seed;
  return () => {
    state = (state + 0x6d2b79f5) | 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

/** Weights of a bootstrap sample of days, with replacement. */
function resample(days: number, random: () => number): number[] {
  const weights = new Array<number>(days).fill(0);
  for (let i = 0; i < days; i++) weights[Math.floor(random() * days)]!++;
  return weights;
}

function range(samples: number[]): Range {
  const sorted = [...samples].sort((a, b) => a - b);
  const at = (q: number) => {
    const h = (sorted.length - 1) * q;
    const low = Math.floor(h);
    const high = Math.min(low + 1, sorted.length - 1);
    return sorted[low]! + (h - low) * (sorted[high]! - sorted[low]!);
  };
  return [at(0.1), at(0.9)];
}

/** How the fitted log factor reads: the allowance is the inverse of cost. */
function factor(variable: Variable, x: number): number {
  return Math.exp(variable.type === "allowance" ? -x : x);
}

function changeVariable(variable: Variable, models: string[]): ChangeVariable {
  switch (variable.type) {
    case "allowance":
      return { type: "allowance" };
    case "model":
      return { type: "model", model: models[variable.model]! };
    case "kind":
      return { type: "tokenKind", kind: KINDS[variable.kind]! };
    case "cell":
      return {
        type: "cell",
        model: models[variable.model]!,
        kind: KINDS[variable.kind]!,
      };
  }
}

export interface CapacityFit {
  /** The level, changes and day values; ranges of the fit still to come. */
  result: CapacityResult;
  /** The same result with the bootstrap ranges filled in. */
  bands: () => CapacityResult;
}

export function fitCapacity(response: UsageCapacityResponse): CapacityFit {
  const wireDays = response.row.days;
  const fitDays = wireDays.filter(isFitDay);
  const fittedRise = fitDays.reduce((sum, day) => sum + summarize(day).rise, 0);
  if (fitDays.length < MIN_FIT_DAYS || fittedRise < MIN_RISE) {
    const result = notEnoughData(wireDays);
    return { result, bands: () => result };
  }

  const row = new FitRow(wireDays);
  let fit = fitRow(row);
  const source = measuresCacheReadAndOutput(fit)
    ? null
    : borrowSource(response.siblings);
  if (source) fit = fitRow(row, kindRatios(source.fit));

  const totalTokens = row.totals.reduce((a, b) => a + b, 0);
  const mix = row.totals.map((value) => value / totalTokens);
  const level = (theta: number[]) => 1 / dot(theta, mix);

  const cuts = fit.cuts;
  const starts = cuts.map((cut) => fitDays[cut]!.start);
  const calendarDay = (start: number) =>
    Math.round((start - fitDays[0]!.start) / 86400);

  /** The raw level of each segment, from days weighted as given. */
  const rawLevels = (weights: number[]) =>
    cuts.map((cut, s) => {
      let tokens = 0;
      let rise = 0;
      for (let day = cut; day < (cuts[s + 1] ?? row.days.length); day++) {
        tokens += weights[day]! * row.tokens[day]!.reduce((a, b) => a + b, 0);
        rise += weights[day]! * row.rise[day]!;
      }
      return { tokens, rise };
    });
  /** Null without any rise. */
  const perRise = ({ tokens, rise }: { tokens: number; rise: number }) =>
    rise > 0 ? tokens / rise : null;
  const raw = rawLevels(row.days.map(() => 1)).map(perRise);

  const summaries = wireDays.map(summarize);
  const averagePoints: Point[] = [];
  const rawPoints: Point[] = [];
  wireDays.forEach((day, i) => {
    const { rise, tokens } = summaries[i]!;
    const count = dayTokenCount(day);
    if (rise <= 0 || count <= 0) return;
    const segment = stretchOf(starts, day.start);
    // The costs in force on the day's date.
    const theta = fit.theta[segment]!;
    let cost = 0;
    for (const t of tokens) {
      const model = Math.max(0, row.models.indexOf(t.model));
      KINDS.forEach((kind, k) => {
        cost += (t[kind] / 1e6) * theta[model * KINDS.length + k]!;
      });
    }
    const point = {
      day: i,
      calendarDay: calendarDay(day.start),
      segment,
      rise,
      pieces: day.pieces,
      suspect: day.suspect,
    };
    averagePoints.push({ ...point, value: (cost * level(theta)) / rise });
    rawPoints.push({ ...point, value: count / 1e6 / rise });
  });
  const average = dayRanges(averagePoints);
  const rawDays = dayRanges(rawPoints);

  const days: CapacityDay[] = wireDays.map((day, i) => ({
    start: day.start,
    end: day.end,
    suspect: day.suspect,
    origin: day.origin,
    rise: summaries[i]!.rise,
    tokens: summaries[i]!.tokens,
    averageMix: average.values.get(i) ?? null,
    raw: rawDays.values.get(i) ?? null,
  }));

  // Kinds are measured by the fit their ratios come from.
  const ratioRef = source ? source.row.ref : row.ref;
  const ratioFit = source ? source.fit : fit;
  const measuredKind = KINDS.map(
    (_, kind) =>
      kind === ratioRef || baseIndex(ratioFit, { type: "kind", kind }) >= 0,
  );
  const measuredModel = row.models.map(
    (_, model) => model === 0 || baseIndex(fit, { type: "model", model }) >= 0,
  );

  /** Segment costs, with their ranges once there are samples. */
  const costs = (
    segment: number,
    samples: number[][][] | null,
  ): CapacitySegment["costs"] => {
    const days = row.tokens.slice(cuts[segment], cuts[segment + 1]);
    return row.models.map((model, m) => ({
      model,
      cells: Object.fromEntries(
        KINDS.map((kind, k): [TokenKind, CostCell] => {
          const cell = m * KINDS.length + k;
          if (row.totals[cell]! <= 0) return [kind, { unusable: "noTokens" }];
          if (!days.some((tokens) => tokens[cell]! > 0))
            return [kind, { unusable: "noTokensInSegment" }];
          if (!measuredModel[m] || !measuredKind[k])
            return [kind, { unusable: "notMeasurable" }];
          const value = 1 / thetaAt(fit, cuts[segment]!)[cell]!;
          if (!samples) return [kind, { value, range: null }];
          const [low, high] = range(samples.map((t) => t[segment]![cell]!));
          return [
            kind,
            high > MAX_COST_SPAN * low
              ? { unusable: "rangeTooWide" }
              : { value, range: [1 / high, 1 / low] },
          ];
        }),
      ) as Record<TokenKind, CostCell>,
    }));
  };

  const segments: CapacitySegment[] = cuts.map((cut, s) => {
    const fittedDays = (cuts[s + 1] ?? row.days.length) - cut;
    return {
      start: starts[s]!,
      end: starts[s + 1] ?? fitDays.at(-1)!.end,
      fittedDays,
      provisional: fittedDays < SETTLED_DAYS,
      averageMix: { value: level(thetaAt(fit, cut)), range: null },
      raw: raw[s] === null ? null : { value: raw[s]!, range: null },
      costs: costs(s, null),
    };
  });

  const breaks = [...fit.breaks].sort((a, b) => a.start - b.start);
  const paramOf = (b: (typeof breaks)[number]) => fit.params.indexOf(b);
  const result: CapacityResult = {
    outcome: "fit",
    days,
    segments,
    changes: breaks.map((b) => ({
      at: fitDays[b.start]!.start,
      variable: changeVariable(b.variable, row.models),
      factor: factor(b.variable, fit.x[paramOf(b)]!),
      range: null,
    })),
    models: row.models,
    borrowedFrom: source && {
      account: source.wire.account,
      id: source.wire.id,
      label: source.wire.label,
    },
    uncalibrated: average.uncalibrated,
  };

  const bands = (): CapacityResult => {
    const random = generator(SEED);
    const xs: number[][] = [];
    const thetas: number[][][] = [];
    const rawSamples: (number | null)[][] = [];
    for (let i = 0; i < RESAMPLES; i++) {
      // Borrowed ratios are resampled too.
      let offset = fit.offset;
      if (source) {
        const refit = lm(
          source.row,
          source.fit.params,
          resample(source.row.days.length, random),
          source.fit.offset,
          source.fit.x,
          12,
        );
        const ratios = kindRatios(refit);
        offset = offset.map((_, cell) => ratios[cell % KINDS.length]!);
      }
      const weights = resample(row.days.length, random);
      const sample = lm(row, fit.params, weights, offset, fit.x, 12);
      xs.push(sample.x);
      thetas.push(cuts.map((cut) => thetaAt(sample, cut)));
      rawSamples.push(rawLevels(weights).map(perRise));
    }
    return {
      ...result,
      segments: segments.map((segment, s) => ({
        ...segment,
        averageMix: {
          value: segment.averageMix.value,
          range: range(thetas.map((t) => level(t[s]!))),
        },
        // A sample without any rise in a segment says nothing about it.
        raw: segment.raw && {
          value: segment.raw.value,
          range: range(rawSamples.flatMap((l) => l[s] ?? [])),
        },
        costs: costs(s, thetas),
      })),
      changes: result.changes.map((change, c) => {
        const b = breaks[c]!;
        const ends = range(xs.map((x) => x[paramOf(b)]!)).map((x) =>
          factor(b.variable, x),
        );
        return {
          ...change,
          range: [Math.min(...ends), Math.max(...ends)],
        };
      }),
    };
  };
  return { result, bands };
}
