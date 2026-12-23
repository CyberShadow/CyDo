/**
 * The factored cost model, cost = A(t) M_model(t) K_kind(t) D_model,kind(t) in
 * percent of the limit per MTok, fitted in logs by damped least squares, with
 * single-variable breaks added while the scan test of `scan.ts` finds more
 * than noise.
 *
 * The dominant model has M = 1 and the reference kind has K = 1. A port of
 * `GRow`, `Fit`, `lm`, `start`, `refresh`, `floor_s` and `set_noise` of the
 * Python reference. Unlike it, every factor of a returned fit but the overall
 * scale is one the data can measure, a break is only dated on a day its
 * variable was used, and the size of a change has no limit of its own.
 */
import { KINDS, type FitRow } from "./fitRow";
import { dot, eigen, solve, times, zeros, type Matrix } from "./linalg";
import { Scanner, type ScanVariable } from "./scan";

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
 * A break is added while noise alone would give a gain as large as the best one
 * with a probability below this: about 1 to 2 false changes per 100 looks at
 * a row.
 */
const ALPHA = 0.01;
/** Below this probability, a break not added is reported as possible. */
const ALPHA_POSSIBLE = 0.05;
/**
 * The breaks fitted to take the residuals of a test from, so that changes not
 * yet added do not count as noise. With one, a temporary change, which needs
 * two, counts as noise and hides itself.
 */
const TENTATIVE_BREAKS = 2;
/**
 * A narrower variable is preferred to a broader one if it fits better and,
 * beside the broader break, still adds a gain with a probability below this. It
 * can be loose because a narrow label must pass both. It is a preference, not a
 * confidence, and is not shown.
 */
const NARROWER_P = 0.2;
/** A narrower explanation of a break is looked for this many calendar days
 * around it. */
const NEAR = 3;
/** Dates refitted per variable: the best ones by estimated gain. */
const REFITTED = 3;
/**
 * The most breaks, best estimated gain first, refitted in search of one that
 * can be measured, to take the residuals of a test from. It bounds the refits
 * of a history with many breaks that cannot; with none among them, no further
 * break is looked for.
 */
const TENTATIVE_TRIED = 20;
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
  /** For each break, the probability that noise alone gives its step's gain. */
  p: number[];
  /**
   * A further break that is not certain enough to add: its log factor, and the
   * probability that noise alone gives the gain it is judged by.
   */
  possible: { added: Param; x: number; p: number } | null;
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

/** The cells the variable multiplies. */
function cellsIn(row: FitRow, v: Variable): number[] {
  return cellsOf(row, v).flatMap((used, cell) => (used ? [cell] : []));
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
  /** Null: every day once, which needs no pass over the days. */
  weights: number[] | null,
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
  if (weights)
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
  else {
    const size = n * n + n + 1;
    const totals = row.totalsBefore;
    cuts.forEach((cut, s) => {
      const from = cut * size;
      const to = (cuts[s + 1] ?? row.days.length) * size;
      let k = 0;
      for (let a = 0; a < n; a++)
        for (let b = 0; b < n; b++, k++)
          grams[s]![a]![b] = totals[to + k]! - totals[from + k]!;
      for (let a = 0; a < n; a++, k++)
        moments[s]![a] = totals[to + k]! - totals[from + k]!;
      square += totals[to + k]! - totals[from + k]!;
    });
  }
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
    fit = lm(row, params, null, fit.offset, params.map(initial), iterations);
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
export function startFit(row: FitRow, kindRatios: number[] | null): Fit {
  const offset = Array.from({ length: row.cells }, (_, cell) =>
    kindRatios ? kindRatios[cell % KINDS.length]! : 0,
  );
  let rise = 0;
  let cost = 0;
  row.days.forEach((_, day) => {
    rise += row.rise[day]!;
    row.tokens[day]!.forEach((value, cell) => {
      cost += value * Math.exp(offset[cell]!);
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
    lm(row, params, null, offset, params.map(initial), 60),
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
function settle(row: FitRow, candidate: Fit, borrowed: boolean): Fit | null {
  const initial = (param: Param) =>
    candidate.x[candidate.params.indexOf(param)] ?? 0;
  const attempt = (fit: Fit) => {
    const kept = dropUnmeasurable(row, fit, initial, 40);
    return breaksMeasurable(kept) ? kept : null;
  };
  const missing = baseParams(row, borrowed).filter(
    (base) => !candidate.params.some((p) => isSameParam(p, base)),
  );
  if (missing.length) {
    const params = [...candidate.params, ...missing];
    const retried = attempt(
      lm(row, params, null, candidate.offset, params.map(initial), 40),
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

/** The days a variable may break on, given the breaks it already has. */
function allowedStarts(row: FitRow, fit: Fit, variable: Variable): number[] {
  const D = row.days.length;
  const active = activeDays(row, variable);
  /** Active days before each day. */
  const before = [0];
  for (const a of active) before.push(before.at(-1)! + (a ? 1 : 0));
  const need = variable.type === "allowance" ? MIN_DAYS : MIN_ACTIVE;
  const same = [
    0,
    ...fit.params
      .filter((p) => p.start > 0 && sameVariable(p.variable, variable))
      .map((p) => p.start)
      .sort((a, b) => a - b),
    D,
  ];
  const out: number[] = [];
  let s = 0;
  for (let start = 1; start < D; start++) {
    while (same[s + 1]! <= start) s++;
    const from = same[s]!;
    const to = same[s + 1]!;
    if (
      active[start] &&
      from !== start &&
      before[start]! - before[from]! >= need &&
      before[to]! - before[start]! >= need &&
      start - from >= MIN_DAYS &&
      to - start >= MIN_DAYS
    )
      out.push(start);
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
function noiseFloor(row: FitRow, fit: Fit): number {
  const cost = predictedRise(row, fit);
  const usable = row.days.map((_, i) => row.rise[i]! >= 1 && cost[i]! > 0);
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
 * The evidence as the test weighs it: each day's blocks also share an error, of
 * the noise floor of `fit`. The shown fit keeps its own weights.
 */
export function testRowOf(
  row: FitRow,
  predicted: number[] | null,
  fit: Fit,
): FitRow {
  const testRow = row.copy();
  testRow.setNoise(predicted, noiseFloor(row, fit));
  return testRow;
}

/** The factors of `fit`, fitted with the weights of the test. */
export function testFit(testRow: FitRow, fit: Fit): Fit {
  return lm(testRow, fit.params, null, fit.offset, fit.x, 25);
}

/**
 * The gains of every break `test` may still get, of the variables and days that
 * `keep` accepts, ready to be tested. Undefined if there is none.
 */
export function openScan(
  scanner: Scanner,
  row: FitRow,
  test: Fit,
  keep: (variable: Variable, start: number) => boolean = () => true,
) {
  const scanned: ScanVariable[] = variables(row)
    .map((variable) => ({
      variable,
      cells: cellsIn(row, variable),
      starts: allowedStarts(row, test, variable).filter((start) =>
        keep(variable, start),
      ),
    }))
    .filter((v) => v.starts.length);
  if (!scanned.length) return undefined;
  const opened = scanner.open(
    test,
    (day) => thetaAt(test, day),
    test.params.map((p) => cellsIn(row, p.variable)),
    scanned,
  );
  return { ...opened, variables: scanned.map((v) => v.variable) };
}

/**
 * Adds breaks while the scan statistic is significant. A break may represent
 * its variable's breadth only if its own gain is significant; of the broadest
 * breadth that has one, the best-fitting is taken. A narrower variable within
 * a few days replaces it if it fits better and that variable, on that day,
 * adds a gain beside it, by the same test run on the fit with the broader
 * break. A break that is only nearly significant is named the same way, and
 * reported as possible. So is one when the step is significant but no break
 * can be named that is: it is then judged by its own gain.
 */
function greedy(
  row: FitRow,
  testRow: FitRow,
  kindRatios: number[] | null,
): GreedyFit {
  const borrowed = kindRatios !== null;
  const scanner = new Scanner(testRow);
  let fit = startFit(row, kindRatios);
  let test = testFit(testRow, fit);
  const breaks: Param[] = [];
  const p: number[] = [];
  let possible: GreedyFit["possible"] = null;

  /** The fits with `added` as a further break, unless it cannot be measured. */
  const withBreak = (from: Fit, added: Param) => {
    const next = settle(
      row,
      lm(row, [...from.params, added], null, from.offset, [...from.x, 0], 15),
      borrowed,
    );
    if (!next) return undefined;
    const nextTest = testFit(testRow, next);
    return { added, fit: next, test: nextTest, score: nextTest.error };
  };

  /** Of several such fits, the one with the smallest error. */
  const bestFit = <T extends { score: number }>(fits: T[]) =>
    fits.reduce((x, y) => (y.score < x.score ? y : x));

  while (breaks.length < MAX_BREAKS) {
    const opened = openScan(scanner, row, test);
    if (!opened) break;
    const ranked = (gains: typeof opened.gains) =>
      gains.filter((g) => g.gain > 0).sort((x, y) => y.gain - x.gain);
    const ordered = ranked(opened.gains);
    if (!ordered.length) break;
    const highest = ordered[0]!.gain;
    const firstUsable = (gains: typeof ordered, from: Fit) => {
      for (const g of gains.slice(0, TENTATIVE_TRIED)) {
        const found = withBreak(from, g.param);
        if (found) return found;
      }
      return undefined;
    };
    // The residuals of the test are those beside the most promising breaks.
    // Without a significant gain these are the only refits.
    let clean = firstUsable(ordered, fit);
    if (!clean) break;
    let tentative = 1;
    for (; tentative < TENTATIVE_BREAKS; tentative++) {
      const further = openScan(scanner, row, clean.test);
      if (!further) break;
      const next = firstUsable(ranked(further.gains), clean.fit);
      if (!next) break;
      clean = next;
    }
    const beyond = clean.test;
    const noise = scanner.noiseOf(
      beyond,
      (day) => thetaAt(beyond, day),
      tentative,
    );
    const pOf = opened.test(highest, noise);
    const stepP = pOf(highest);
    if (stepP >= ALPHA_POSSIBLE) break;

    const candidates = opened.variables.flatMap((variable) =>
      ordered
        .filter((g) => g.param.variable === variable)
        .slice(0, REFITTED)
        .flatMap((g) => {
          const refitted = withBreak(fit, g.param);
          return refitted ? [{ ...refitted, gain: g.gain }] : [];
        }),
    );
    const qualifying = (alpha: number) =>
      candidates.filter((c) => pOf(c.gain) < alpha);
    let able = stepP < ALPHA ? qualifying(ALPHA) : [];
    const add = able.length > 0;
    if (!add) able = qualifying(ALPHA_POSSIBLE);
    if (!able.length) break;
    const broadest = Math.min(...able.map((c) => RANK[c.added.variable.type]));
    let pick: NonNullable<ReturnType<typeof withBreak>> = bestFit(
      able.filter((c) => RANK[c.added.variable.type] === broadest),
    );
    for (const rank of [RANK.model, RANK.cell]) {
      if (rank <= broadest) continue;
      const day = row.days[pick.added.start]!;
      const beside = openScan(
        scanner,
        row,
        pick.test,
        (v, t) => RANK[v.type] === rank && Math.abs(row.days[t]! - day) <= NEAR,
      );
      if (!beside) continue;
      const highestBeside = Math.max(...beside.gains.map((g) => g.gain));
      const pBeside = beside.test(highestBeside, noise);
      const narrower = beside.gains
        .filter((g) => pBeside(g.gain) < NARROWER_P)
        .flatMap((g) => {
          const refitted = withBreak(fit, g.param);
          return refitted && refitted.score < pick.score ? [refitted] : [];
        });
      if (narrower.length) pick = bestFit(narrower);
    }

    if (!add) {
      // A significant step says nothing about a break it could not name.
      const own = opened.gains.find((g) => isSameParam(g.param, pick.added))!;
      const judged = stepP < ALPHA ? pOf(own.gain) : stepP;
      if (judged < ALPHA_POSSIBLE) {
        const x = pick.fit.x[pick.fit.params.indexOf(pick.added)]!;
        possible = { added: pick.added, x, p: judged };
      }
      break;
    }
    breaks.push(pick.added);
    p.push(stepP);
    fit = pick.fit;
    test = pick.test;
  }
  return { ...fit, breaks, p, possible };
}

/** Two rounds: the noise weights of the second come from the first fit. */
export function fitRow(
  row: FitRow,
  kindRatios: number[] | null = null,
): GreedyFit {
  row.setNoise(null);
  const first = greedy(
    row,
    testRowOf(row, null, startFit(row, kindRatios)),
    kindRatios,
  );
  const predicted = row.blocks.map((block) =>
    dot(block.tokens, thetaAt(first, block.day)),
  );
  row.setNoise(predicted);
  return greedy(row, testRowOf(row, predicted, first), kindRatios);
}
