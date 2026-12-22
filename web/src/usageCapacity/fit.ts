/**
 * The factored cost model, cost = A(t) M_model(t) K_kind(t) D_model,kind(t) in
 * percent of the limit per MTok, fitted in logs by damped least squares, with
 * single-variable breaks added greedily.
 *
 * The dominant model has M = 1 and the reference kind has K = 1. A port of
 * `GRow`, `Fit`, `lm`, `start`, `refresh`, `proposals`, `floor_s`, `excess`,
 * `greedy(rule="clear", scale=2)` and `set_noise` of the Python reference.
 * Unlike it, every factor of a returned fit but the overall scale is one the
 * data can measure, a break is only dated on a day its variable was used, and
 * the size of a change has no limit of its own.
 */
import { KINDS, type FitRow } from "./fitRow";
import {
  dot,
  eigen,
  pseudoInverse,
  solve,
  times,
  zeros,
  type Matrix,
} from "./linalg";

/**
 * A factor whose log standard error exceeds this stays at 1: the data cannot
 * measure it.
 */
const MAX_SE = 0.5;
/**
 * A log factor beyond this cannot be measured either, for a break as for a
 * factor of the whole history. It sits just inside the solver's clip at 8, so
 * no factor stopped by that numerical bound is ever kept or reported.
 */
const MAX_LOG = 7;
/** The solver's numerical bound on each log parameter. */
const SOLVER_BOUND = 8;
/**
 * Factors are indistinguishable when a combination of their effects, each
 * scaled to unit length so that token units do not matter, has less than this
 * squared length. Proportional tokens leave about 1e-16, from rounding alone; a
 * direction this short has a standard error far above the cutoff even where it
 * is real.
 */
const INDISTINCT = 1e-8;
/** A factor takes part in such a combination from this weight in it on. */
const TAKES_PART = 1e-4;
/**
 * Stop when the 80th percentile of the day errors is within the noise floor's
 * 80% range: more breaks would explain noise. This is the bound, in those units.
 */
const NOISE_BOUND = 1;
/**
 * A break must improve the fit by this many BIC penalties. That does not rule
 * out false breaks. Of synthetic 30-day histories without any change, one was
 * reported in 1.5 to 4% at a day scatter of 6% (log standard deviation), 7 to
 * 10% at 13% and 9 to 13% at 20 to 27%; with two models, in 5% at 6% rising to
 * 12% at 27%. 40-day ones of another design had up to 10% at 6%. The factor
 * and range of a change say how far to trust it.
 */
const BREAK_PENALTY = 2;
/**
 * A narrower variable must beat a broader one by this much squared error, a
 * likelihood ratio of about 20: mix changes imitate kind and cell changes.
 */
const NARROWER_MARGIN = 6;
/**
 * Days with evidence required on each side of a break of any variable. Shorter
 * segments fit single odd days.
 */
const MIN_DAYS = 4;
/**
 * A variable narrower than the allowance also needs this many active days on
 * each side: days that say nothing about it do not date its change. A model is
 * active on a day with more than a small share of the tokens, a kind with any
 * tokens of it, a cell when its model is active and it has tokens.
 */
const MIN_ACTIVE = 3;
/** A safety limit on the number of breaks. */
const MAX_BREAKS = 8;

/** The 80th percentile of the absolute value of a standard normal variable. */
export const Z80 = 1.2816;

export type Variable =
  | { type: "allowance" }
  | { type: "model"; model: number }
  | { type: "kind"; kind: number }
  | { type: "cell"; model: number; kind: number };

export interface Param {
  variable: Variable;
  /** The day index the factor applies from; 0 for a factor of the whole history. */
  start: number;
}

export interface Fit {
  params: Param[];
  x: number[];
  /** Fixed log cost per cell: borrowed kind ratios. */
  offset: number[];
  /** First day of each stretch of equal costs, and its cost per cell. */
  cuts: number[];
  theta: Matrix;
  error: number;
  hessian: Matrix;
}

export interface GreedyFit extends Fit {
  /** The parameters added as breaks, in the order found. */
  breaks: Param[];
}

const RANK = { allowance: 0, model: 1, kind: 1, cell: 2 } as const;

export function sameVariable(a: Variable, b: Variable): boolean {
  return variableKey(a) === variableKey(b);
}

function variableKey(v: Variable): string {
  return `${v.type}:${"model" in v ? v.model : ""}:${"kind" in v ? v.kind : ""}`;
}

/** Whether the variable multiplies the cost of each cell. */
function cellsOf(row: FitRow, v: Variable): number[] {
  return Array.from({ length: row.cells }, (_, cell) => {
    const model = Math.floor(cell / KINDS.length);
    const kind = cell % KINDS.length;
    return (!("model" in v) || v.model === model) &&
      (!("kind" in v) || v.kind === kind)
      ? 1
      : 0;
  });
}

/** Index of the stretch containing the day. */
export function stretchOf(cuts: number[], day: number): number {
  let i = 0;
  while (i + 1 < cuts.length && cuts[i + 1]! <= day) i++;
  return i;
}

export function thetaAt(fit: Fit, day: number): number[] {
  return fit.theta[stretchOf(fit.cuts, day)]!;
}

/** Predicted rise of each day. */
function predictedRise(row: FitRow, fit: Fit): number[] {
  return row.tokens.map((cells, day) => dot(cells, thetaAt(fit, day)));
}

/**
 * The days between two breaks share the same costs, so their equations are
 * added together before solving.
 */
export function breakCuts(params: Param[]): number[] {
  return [...new Set([0, ...params.map((p) => p.start)])].sort((a, b) => a - b);
}

export function lm(
  row: FitRow,
  params: Param[],
  weights: number[],
  offset: number[],
  initial: number[],
  iterations: number,
  cuts = breakCuts(params),
): Fit {
  const n = row.cells;
  const masks = params.map((p) => cellsOf(row, p.variable));
  const grams = cuts.map(() => zeros(n, n));
  const moments = zeros(cuts.length, n);
  let square = 0;
  row.days.forEach((_, day) => {
    const s = stretchOf(cuts, day);
    const w = weights[day]!;
    const gram = grams[s]!;
    for (let a = 0; a < n; a++) {
      moments[s]![a]! += w * row.moment[day]![a]!;
      for (let b = 0; b < n; b++) gram[a]![b]! += w * row.gram[day]![a]![b]!;
    }
    square += w * row.square[day]!;
  });
  const active = cuts.map((cut) =>
    params.flatMap((p, a) => (p.start <= cut ? [a] : [])),
  );

  const evaluate = (x: number[]) => {
    const theta = active.map((list) =>
      offset.map((value, cell) => {
        let log = value;
        for (const a of list) log += x[a]! * masks[a]![cell]!;
        return Math.exp(log);
      }),
    );
    const product = theta.map((t, s) => times(grams[s]!, t));
    let error = square;
    theta.forEach((t, s) => {
      error += dot(product[s]!, t) - 2 * dot(moments[s]!, t);
    });
    return { theta, product, error };
  };

  const normal = (state: ReturnType<typeof evaluate>) => {
    const hessian = zeros(params.length, params.length);
    const gradient = new Array<number>(params.length).fill(0);
    state.theta.forEach((theta, s) => {
      const list = active[s]!;
      const basis = list.map((a) =>
        theta.map((value, cell) => value * masks[a]![cell]!),
      );
      const residual = moments[s]!.map((v, i) => v - state.product[s]![i]!);
      basis.forEach((b, i) => {
        const product = times(grams[s]!, b);
        gradient[list[i]!]! += dot(b, residual);
        basis.forEach((other, j) => {
          hessian[list[j]!]![list[i]!]! += dot(other, product);
        });
      });
    });
    return { hessian, gradient };
  };

  let x = [...initial];
  let state = evaluate(x);
  let lambda = 1e-3;
  for (let iteration = 0; iteration < iterations; iteration++) {
    const { hessian, gradient } = normal(state);
    let accepted: { x: number[]; state: typeof state } | undefined;
    for (let attempt = 0; attempt < 8; attempt++) {
      const damped = hessian.map((line, i) =>
        line.map((v, j) => (i === j ? v + lambda * (v + 1e-3) : v)),
      );
      const step = solve(damped, gradient);
      const next = x.map((v, i) =>
        Math.max(
          -SOLVER_BOUND,
          Math.min(SOLVER_BOUND, v + Math.max(-1.5, Math.min(1.5, step[i]!))),
        ),
      );
      const candidate = evaluate(next);
      if (candidate.error <= state.error + 1e-12) {
        accepted = { x: next, state: candidate };
        break;
      }
      lambda *= 8;
    }
    if (!accepted) break;
    const improvement = state.error - accepted.state.error;
    x = accepted.x;
    state = accepted.state;
    lambda = Math.max(lambda / 8, 1e-7);
    if (improvement < 1e-3) break;
  }
  return {
    params,
    x,
    offset,
    cuts,
    theta: state.theta,
    error: state.error,
    hessian: normal(state).hessian,
  };
}

/**
 * Infinite for a factor the data says nothing about, or cannot tell apart from
 * other factors: a pseudo-inverse alone would report it as well measured.
 */
export function standardErrors(fit: Fit): number[] {
  const scale = fit.hessian.map((line, i) => Math.sqrt(line[i]!));
  const informed = scale.flatMap((s, i) => (s > 0 ? [i] : []));
  const { values, vectors } = eigen(
    informed.map((i) =>
      informed.map((j) => fit.hessian[i]![j]! / (scale[i]! * scale[j]!)),
    ),
  );
  const errors = scale.map(() => Infinity);
  informed.forEach((i, row) => {
    let variance = 0;
    for (let k = 0; k < values.length; k++) {
      const weight = vectors[row]![k]!;
      if (values[k]! >= INDISTINCT) variance += weight ** 2 / values[k]!;
      else if (Math.abs(weight) > TAKES_PART) return;
    }
    errors[i] = Math.sqrt(variance) / scale[i]!;
  });
  return errors;
}

/** The factors of the whole history. Kinds are given when borrowed. */
function baseParams(row: FitRow, borrowed: boolean): Param[] {
  const variables: Variable[] = row.models
    .slice(1)
    .map((_, i) => ({ type: "model", model: i + 1 }));
  if (!borrowed)
    KINDS.forEach((_, kind) => {
      if (kind !== row.ref && row.kindTotal(kind) > 0)
        variables.push({ type: "kind", kind });
    });
  return variables.map((variable) => ({ variable, start: 0 }));
}

/** Everything that can change. Kinds and cells without tokens are left out. */
function variables(row: FitRow): Variable[] {
  const models = row.models.map((_, model) => model);
  const kinds = KINDS.map((_, kind) => kind).filter(
    (kind) => row.kindTotal(kind) > 0,
  );
  return [
    { type: "allowance" },
    ...models.slice(1).map((model): Variable => ({ type: "model", model })),
    ...kinds.map((kind): Variable => ({ type: "kind", kind })),
    ...(models.length > 1
      ? models.flatMap((model) =>
          kinds
            .filter((kind) => row.totals[model * KINDS.length + kind]! > 0)
            .map((kind): Variable => ({ type: "cell", model, kind })),
        )
      : []),
  ];
}

function removeAt<T>(list: T[], i: number): T[] {
  return list.filter((_, j) => j !== i);
}

/** Whether the data measures a factor, of the whole history or of a break. */
function measurable(x: number, se: number): boolean {
  return se <= MAX_SE && Math.abs(x) <= MAX_LOG;
}

/**
 * Drops the factors of the whole history that cannot be measured, the worst
 * first, refitting after each. The allowance, the overall scale, stays.
 */
function dropUnmeasurable(
  row: FitRow,
  fit: Fit,
  weights: number[],
  initial: (param: Param) => number,
  iterations: number,
): Fit {
  for (;;) {
    const se = standardErrors(fit);
    let worst: number | undefined;
    fit.params.forEach((param, i) => {
      if (i === 0 || param.start > 0) return;
      if (measurable(fit.x[i]!, se[i]!)) return;
      if (worst === undefined || se[i]! > se[worst]!) worst = i;
    });
    if (worst === undefined) return fit;
    const params = removeAt(fit.params, worst);
    fit = lm(row, params, weights, fit.offset, params.map(initial), iterations);
  }
}

function breaksMeasurable(fit: Fit): boolean {
  const se = standardErrors(fit);
  return fit.params.every(
    (p, i) => p.start === 0 || measurable(fit.x[i]!, se[i]!),
  );
}

/**
 * Fit without breaks, dropping factors that cannot be measured. `kindRatios`
 * are log kind ratios taken from another row.
 */
export function startFit(
  row: FitRow,
  weights: number[],
  kindRatios: number[] | null,
): Fit {
  const offset = Array.from({ length: row.cells }, (_, cell) =>
    kindRatios ? kindRatios[cell % KINDS.length]! : 0,
  );
  let rise = 0;
  let cost = 0;
  row.days.forEach((_, day) => {
    rise += weights[day]! * row.rise[day]!;
    row.tokens[day]!.forEach((value, cell) => {
      cost += weights[day]! * value * Math.exp(offset[cell]!);
    });
  });
  const level = Math.log(Math.max(rise, 1e-9) / cost);
  const params: Param[] = [
    { variable: { type: "allowance" }, start: 0 },
    ...baseParams(row, kindRatios !== null),
  ];
  const initial = (param: Param) =>
    param.variable.type === "allowance" ? level : 0;
  return dropUnmeasurable(
    row,
    lm(row, params, weights, offset, params.map(initial), 60),
    weights,
    initial,
    60,
  );
}

/**
 * The fit to judge a proposed break by, and to keep: every factor in it can be
 * measured. A break can make a base factor measurable that the unbroken fit
 * could not separate, so the factors held at 1 are tried again, unless that
 * leaves a break unusable. Null if a break is unmeasurable either way.
 */
function settle(
  row: FitRow,
  candidate: Fit,
  weights: number[],
  borrowed: boolean,
): Fit | null {
  const initial = (param: Param) =>
    candidate.x[candidate.params.indexOf(param)] ?? 0;
  const attempt = (fit: Fit) => {
    const kept = dropUnmeasurable(row, fit, weights, initial, 40);
    return breaksMeasurable(kept) ? kept : null;
  };
  const missing = baseParams(row, borrowed).filter(
    (base) => !candidate.params.some((p) => isSameParam(p, base)),
  );
  if (missing.length) {
    const params = [...candidate.params, ...missing];
    const retried = attempt(
      lm(row, params, weights, candidate.offset, params.map(initial), 40),
    );
    if (retried) return retried;
  }
  return attempt(candidate);
}

function isSameParam(a: Param, b: Param): boolean {
  return a.start === b.start && sameVariable(a.variable, b.variable);
}

/** Whether each day says something about the variable. */
function activeDays(row: FitRow, variable: Variable): boolean[] {
  const used = cellsOf(row, variable);
  return row.days.map((_, day) => {
    if (variable.type === "allowance") return true;
    if (variable.type === "model") return row.active[day]![variable.model]!;
    return (
      (variable.type === "kind" || row.active[day]![variable.model]!) &&
      row.tokens[day]!.some((value, cell) => used[cell] && value > 0)
    );
  });
}

/** The best break days of each variable, by the gain of adding it alone. */
function proposals(row: FitRow, fit: Fit, weights: number[]): Param[] {
  const D = row.days.length;
  const on = weights.map((w) => w > 0);
  const theta = row.days.map((_, day) => thetaAt(fit, day));
  const masks = fit.params.map((p) => cellsOf(row, p.variable));
  const gram = row.gram.map((g, day) =>
    g.map((line) => line.map((v) => v * weights[day]!)),
  );
  const basis = theta.map((t, day) =>
    fit.params.map((p, a) =>
      t.map((v, cell) => (p.start <= day ? v * masks[a]![cell]! : 0)),
    ),
  );
  const residual = theta.map((t, day) =>
    times(row.gram[day]!, t).map(
      (v, i) => weights[day]! * (row.moment[day]![i]! - v),
    ),
  );
  const inverse = pseudoInverse(fit.hessian);
  const out: Param[] = [];
  for (const variable of variables(row)) {
    const mask = cellsOf(row, variable);
    // Sums over the days from each day on.
    const h = new Array<number>(D + 1).fill(0);
    const g = new Array<number>(D + 1).fill(0);
    const c = zeros(D + 1, fit.params.length);
    for (let day = D - 1; day >= 0; day--) {
      const b = theta[day]!.map((v, cell) => v * mask[cell]!);
      const product = times(gram[day]!, b);
      h[day] = h[day + 1]! + dot(b, product);
      g[day] = g[day + 1]! + dot(b, residual[day]!);
      c[day] = basis[day]!.map((own, a) => c[day + 1]![a]! + dot(own, product));
    }
    const gain = row.days.map((_, day) => {
      const schur = h[day]! - dot(c[day]!, times(inverse, c[day]!));
      return schur > 1 ? g[day]! ** 2 / schur : -1;
    });
    const used = activeDays(row, variable);
    const active = on.map((value, day) => value && used[day]!);
    const need = variable.type === "allowance" ? MIN_DAYS : MIN_ACTIVE;
    const same = [
      0,
      ...fit.params
        .filter((p) => p.start > 0 && sameVariable(p.variable, variable))
        .map((p) => p.start),
      D,
    ];
    const count = (flags: boolean[], from: number, to: number) =>
      flags.slice(from, to).filter(Boolean).length;
    const found: { gain: number; start: number }[] = [];
    for (let start = 1; start < D; start++) {
      if (!active[start] || gain[start]! <= 0) continue;
      const from = Math.max(...same.filter((z) => z <= start));
      const to = Math.min(...same.filter((z) => z > start));
      if (
        from !== start &&
        count(active, from, start) >= need &&
        count(active, start, to) >= need &&
        count(on, from, start) >= MIN_DAYS &&
        count(on, start, to) >= MIN_DAYS
      )
        found.push({ gain: gain[start]!, start });
    }
    found.sort((a, b) => b.gain - a.gain || b.start - a.start);
    for (const { start } of found.slice(0, 3)) out.push({ variable, start });
  }
  return out;
}

/**
 * The smallest constant scatter for which 80% of the errors lie within their
 * 80% range, given each one's rounding variance.
 */
export function calibrate(errors: number[], rounding: number[]): number {
  const needed = errors
    .map((e, i) => Math.sqrt(Math.max(0, (e / Z80) ** 2 - rounding[i]!)))
    .sort((a, b) => a - b);
  const n = needed.length;
  return needed[Math.min(n - 1, Math.ceil(0.8 * (n + 1)) - 1)]!;
}

/** Noise floor: scatter of each day against its neighbours. */
function noiseFloor(row: FitRow, fit: Fit, weights: number[]): number {
  const cost = predictedRise(row, fit);
  const usable = row.days.map(
    (_, i) => weights[i]! > 0 && row.rise[i]! >= 1 && cost[i]! > 0,
  );
  const errors: number[] = [];
  const rounding: number[] = [];
  row.days.forEach((day, i) => {
    if (!usable[i]) return;
    let rise = 0;
    let neighbours = 0;
    row.days.forEach((other, j) => {
      if (j === i || !usable[j] || Math.abs(other - day) > 3) return;
      rise += row.rise[j]!;
      neighbours += cost[j]!;
    });
    if (rise < 10) return;
    errors.push(Math.log(cost[i]! / row.rise[i]! / (neighbours / rise)));
    rounding.push(1 / 6 / row.rise[i]! ** 2);
  });
  return errors.length >= 5 ? calibrate(errors, rounding) : 0.1;
}

/**
 * 80th percentile of the day errors in units of the noise floor's 80% range.
 * Without any day of a whole point there is nothing to explain.
 */
function excess(
  row: FitRow,
  fit: Fit,
  weights: number[],
  floor: number,
): number {
  const predicted = predictedRise(row, fit);
  const z: number[] = [];
  row.days.forEach((_, i) => {
    const rise = row.rise[i]!;
    if (weights[i]! > 0 && rise >= 1 && predicted[i]! > 1e-9)
      z.push(
        Math.abs(Math.log(predicted[i]! / rise)) /
          Math.sqrt(1 / 6 / rise ** 2 + floor * floor),
      );
  });
  if (!z.length) return 0;
  z.sort((a, b) => a - b);
  return z[Math.min(z.length - 1, Math.ceil(0.8 * (z.length + 1)) - 1)]! / Z80;
}

export interface Candidate {
  added: Param;
  /** Squared error, with the charge for restored factors. */
  score: number;
}

/**
 * The lowest score among the candidates that qualify: a narrower variable must
 * beat the best of every broader rank by more than the margin.
 */
export function chooseBreak<T extends Candidate>(candidates: T[]): T {
  const rank = (c: T) => RANK[c.added.variable.type];
  return candidates
    .filter((c) =>
      candidates.every(
        (other) =>
          rank(other) >= rank(c) || c.score < other.score - NARROWER_MARGIN,
      ),
    )
    .reduce((a, b) => (b.score < a.score ? b : a));
}

function greedy(
  row: FitRow,
  weights: number[],
  kindRatios: number[] | null,
): GreedyFit {
  const borrowed = kindRatios !== null;
  let fit = startFit(row, weights, kindRatios);
  const n = row.blocks.filter((block) => weights[block.day]! > 0).length;
  const penalty = BREAK_PENALTY * 2 * Math.log(n);
  const breaks: Param[] = [];
  while (breaks.length < MAX_BREAKS) {
    if (excess(row, fit, weights, noiseFloor(row, fit, weights)) <= NOISE_BOUND)
      break;
    // Every proposal is judged by the fit that would be kept, before any choice
    // between them.
    const candidates = proposals(row, fit, weights).flatMap((added) => {
      const proposed = lm(
        row,
        [...fit.params, added],
        weights,
        fit.offset,
        [...fit.x, 0],
        15,
      );
      const next = settle(row, proposed, weights, borrowed);
      if (!next) return [];
      // Factors tried again are charged; dropped ones earn nothing.
      const restored = next.params.filter(
        (p) => !proposed.params.includes(p),
      ).length;
      return [
        {
          score: next.error + 1.5 * Math.log(n) * restored,
          fit: next,
          added,
        },
      ];
    });
    if (!candidates.length) break;
    const chosen = chooseBreak(candidates);
    if (fit.error - chosen.score < penalty) break;
    breaks.push(chosen.added);
    fit = chosen.fit;
  }
  return { ...fit, breaks };
}

/** Two rounds: the noise weights of the second come from the first fit. */
export function fitRow(
  row: FitRow,
  kindRatios: number[] | null = null,
): GreedyFit {
  const weights = row.days.map(() => 1);
  row.setNoise(null);
  const first = greedy(row, weights, kindRatios);
  row.setNoise(
    row.blocks.map((block) => dot(block.tokens, thetaAt(first, block.day))),
  );
  return greedy(row, weights, kindRatios);
}
