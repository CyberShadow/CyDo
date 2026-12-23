/**
 * Is the best further break of a fit more than noise?
 *
 * The scan statistic is the largest gain over every (variable, day) that may
 * break, where the gain is the score test's estimate of the drop in squared
 * error, G(t)^2 / schur(t), with all fitted factors free. Its null distribution
 * comes from redrawing the residuals of whole days and rescanning. Gains are
 * quadratic in sums that are linear in the residuals, so a simulated scan needs
 * no refit: the effect of refitting the other factors is the projection
 * `q(t) . g`, whose matrices do not depend on the noise.
 *
 * The gain is an approximation. Its matrices come from the row's noise model,
 * in which the error a day's blocks share is proportional to the rise that the
 * weights were built from, while the residual moments take it in proportion to
 * the rise the current fit predicts. p stays calibrated because the observed
 * and the simulated residuals take the same path.
 *
 * Days count as independent. If neighbouring days err together, unchanged
 * histories show a change more often than the significance level says.
 */
import type { FitRow } from "./fitRow";
import type { Fit, Param, Variable } from "./fit";
import { dot, pseudoInverse } from "./linalg";

/** The most simulations per test: enough to resolve p = 0.01. */
const MAX_SIMULATIONS = 999;
/**
 * A test stops, not significant, once this many simulations reach the observed
 * statistic. Unchanged histories usually need under 100 draws.
 */
const STOP_REACHED = 30;
/**
 * With no draw reaching the observed statistic, a test stops from this many
 * draws on once a Gumbel tail fitted to them puts p below `SURE_TAIL`. Clear
 * changes need about this many.
 */
const SURE_DRAWS = 100;
const SURE_TAIL = 1e-4;
/**
 * Draws between two looks at that tail. A look passes over all draws, and
 * every look is another chance for a lucky fit to stop the test early.
 */
const TAIL_CHECK_EVERY = 50;
/** Degrees of freedom a tentative break takes besides its size. Without them,
 * unchanged synthetic 30-day histories showed a change in 3.6% of cases at a
 * significance level of 1%, against 1.5% with them. */
const TENTATIVE_CHARGE = 3;
/** Fixed, so that p does not flicker. */
const SCAN_SEED = 11;

/** A small seeded generator (mulberry32). */
export function generator(seed: number): () => number {
  let state = seed;
  return () => {
    state = (state + 0x6d2b79f5) | 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

export interface ScanVariable {
  variable: Variable;
  /** Cells the variable multiplies. */
  cells: number[];
  /** Days it may break on. */
  starts: number[];
}

interface Prepared {
  variables: ScanVariable[];
  /** Per variable and start: 1/schur and the projection onto the factors. */
  inverseSchur: Float64Array[];
  projection: Float64Array[];
  theta: Float64Array;
  paramCells: number[][];
}

/** The parts of the scan that do not depend on the noise. */
function prepare(
  row: FitRow,
  fit: Fit,
  thetaOf: (day: number) => number[],
  paramCells: number[][],
  variables: ScanVariable[],
): Prepared {
  const D = row.days.length;
  const n = row.cells;
  const P = fit.params.length;
  const theta = new Float64Array(D * n);
  for (let d = 0; d < D; d++) theta.set(thetaOf(d), d * n);
  const inverse = pseudoInverse(fit.hessian);
  const inverseSchur: Float64Array[] = [];
  const projection: Float64Array[] = [];
  for (const { cells, starts } of variables) {
    const invs = new Float64Array(starts.length);
    const proj = new Float64Array(starts.length * P);
    let h = 0;
    const c = new Float64Array(P);
    let next = starts.length - 1;
    for (let d = D - 1; d >= 0 && next >= 0; d--) {
      const gram = row.gram[d]!;
      const product = new Float64Array(n);
      for (let i = 0; i < n; i++) {
        let sum = 0;
        for (const j of cells) sum += gram[i]![j]! * theta[d * n + j]!;
        product[i] = sum * theta[d * n + i]!;
      }
      for (const j of cells) h += product[j]!;
      for (let a = 0; a < P; a++)
        if (fit.params[a]!.start <= d)
          for (const j of paramCells[a]!) c[a]! += product[j]!;
      if (starts[next] === d) {
        let schur = h;
        for (let a = 0; a < P; a++) {
          const q = dot(inverse[a]!, c);
          proj[next * P + a] = q;
          schur -= q * c[a]!;
        }
        invs[next] = schur > 1 ? 1 / schur : 0;
        next--;
      }
    }
    inverseSchur.push(invs);
    projection.push(proj);
  }
  return { variables, inverseSchur, projection, theta, paramCells };
}

/** Largest gain per variable, given each day's weighted residual moments. */
function scan(
  row: FitRow,
  fit: Fit,
  prepared: Prepared,
  moments: Float64Array,
  onGain?: (variable: number, start: number, gain: number) => void,
): number {
  const D = row.days.length;
  const n = row.cells;
  const P = fit.params.length;
  const { theta, paramCells } = prepared;
  // Tail sums per cell of theta * moment.
  const tail = new Float64Array((D + 1) * n);
  for (let d = D - 1; d >= 0; d--)
    for (let j = 0; j < n; j++)
      tail[d * n + j] =
        tail[(d + 1) * n + j]! + theta[d * n + j]! * moments[d * n + j]!;
  const g = new Float64Array(P);
  for (let a = 0; a < P; a++)
    for (const j of paramCells[a]!)
      g[a]! += tail[fit.params[a]!.start * n + j]!;
  let best = 0;
  prepared.variables.forEach(({ cells, starts }, v) => {
    const invs = prepared.inverseSchur[v]!;
    const proj = prepared.projection[v]!;
    for (let i = 0; i < starts.length; i++) {
      let G = 0;
      const at = starts[i]! * n;
      for (let k = 0; k < cells.length; k++) G += tail[at + cells[k]!]!;
      for (let a = 0; a < P; a++) G -= proj[i * P + a]! * g[a]!;
      const gain = G * G * invs[i]!;
      if (onGain) onGain(v, starts[i]!, gain);
      if (gain > best) best = gain;
    }
  });
  return best;
}

/** Residuals split into one relative effect per day and what is left per block. */
interface Noise {
  dayZ: number[];
  blockZ: number[];
}

/** Centres the errors, and inflates them for the `used` degrees of freedom. */
function standardise(values: number[], used: number): number[] {
  const mean = values.reduce((a, b) => a + b, 0) / values.length;
  const inflate = Math.sqrt(
    values.length / Math.max(values.length - used, values.length / 4),
  );
  return values.map((v) => (v - mean) * inflate);
}

export class Scanner {
  private readonly random = generator(SCAN_SEED);

  constructor(private readonly row: FitRow) {}

  /**
   * Splits each day's errors around a fit into one relative error of the whole
   * day, in its deviations, and what is left per block. The relative error is
   * taken in logs, so that a day at twice the fit weighs as much as one at half.
   */
  private split(thetaOf: (day: number) => number[]) {
    const { row } = this;
    return this.byDay().map((blocks, d) => {
      const theta = thetaOf(d);
      const p = blocks.map((i) => dot(row.blocks[i]!.tokens, theta));
      let info = 0;
      let effect = 0;
      blocks.forEach((i, k) => {
        const w = p[k]! / row.variance[i]!;
        info += p[k]! * w;
        effect += w * (row.blocks[i]!.rise - p[k]!);
      });
      effect /= info;
      const sd = Math.sqrt(row.dayVariance + 1 / info);
      const relative = Math.log(Math.max(1 + effect, 0.01));
      return {
        blocks,
        p,
        info,
        sd,
        z: relative / sd,
        rest: blocks.map((i, k) => row.blocks[i]!.rise - p[k]! * (1 + effect)),
      };
    });
  }

  /** The residuals of a fit, in the units of the row's noise model. */
  noiseOf(
    fit: Fit,
    thetaOf: (day: number) => number[],
    tentative: number,
  ): Noise {
    const { row } = this;
    const days = this.split(thetaOf);
    const blockZ = days.flatMap(({ blocks, p, info, rest }) =>
      blocks.flatMap((i, k) => {
        const v = row.variance[i]!;
        const left = 1 - p[k]! ** 2 / v / info;
        return left > 0.05 ? [rest[k]! / Math.sqrt(v * left)] : [];
      }),
    );
    return {
      dayZ: standardise(
        days.map((day) => day.z),
        fit.params.length + TENTATIVE_CHARGE * tentative,
      ),
      blockZ: blockZ.length ? standardise(blockZ, 0) : [0],
    };
  }

  /** Weighted residual moments X'S^-1 r per day, from the split errors. */
  private moments(thetaOf: (day: number) => number[]): Float64Array {
    const { row } = this;
    const n = row.cells;
    const out = new Float64Array(row.days.length * n);
    this.split(thetaOf).forEach(({ blocks, p, info, sd, z, rest }, d) => {
      const effect = (z * sd) / (1 + row.dayVariance * info);
      blocks.forEach((i, k) => {
        const w = (effect * p[k]! + rest[k]!) / row.variance[i]!;
        for (let j = 0; j < n; j++)
          out[d * n + j]! += w * row.blocks[i]!.tokens[j]!;
      });
    });
    return out;
  }

  private days: number[][] | undefined;
  private byDay(): number[][] {
    if (!this.days) {
      const days = this.row.days.map((): number[] => []);
      this.row.blocks.forEach((block, i) => days[block.day]!.push(i));
      this.days = days;
    }
    return this.days;
  }

  /** Weighted moments X'S^-1 r of residuals redrawn around the fit. */
  private simulator(thetaOf: (day: number) => number[], noise: Noise) {
    const { row } = this;
    const D = row.days.length;
    const n = row.cells;
    const groups = this.byDay();
    // Per block: X/v (sparse is not worth it for so few cells), p, sd.
    const scaled = new Float64Array(row.blocks.length * n);
    const p = new Float64Array(row.blocks.length);
    const sd = new Float64Array(row.blocks.length);
    const daySd = new Float64Array(D);
    const info = new Float64Array(D);
    const keep = new Float64Array(D);
    /** X'V^-1 p per day. */
    const along = new Float64Array(D * n);
    groups.forEach((blocks, d) => {
      const theta = thetaOf(d);
      for (const i of blocks) {
        const v = row.variance[i]!;
        p[i] = dot(row.blocks[i]!.tokens, theta);
        sd[i] = Math.sqrt(v);
        info[d]! += p[i] ** 2 / v;
        for (let j = 0; j < n; j++) {
          scaled[i * n + j] = row.blocks[i]!.tokens[j]! / v;
          along[d * n + j]! += scaled[i * n + j]! * p[i];
        }
      }
      daySd[d] = Math.sqrt(row.dayVariance + 1 / info[d]!);
      // S^-1 p = V^-1 p / (1 + tau^2 p'V^-1 p), if p is the weights' own.
      keep[d] = 1 / (1 + row.dayVariance * info[d]!);
    });
    const out = new Float64Array(D * n);
    const e = new Float64Array(row.blocks.length);
    const dayPool = Float64Array.from(noise.dayZ);
    const blockPool = Float64Array.from(noise.blockZ);
    return () => {
      for (let d = 0; d < D; d++) {
        const donor = Math.floor(this.random() * dayPool.length);
        const effect = dayPool[donor]! * daySd[d]!;
        const blocks = groups[d]!;
        // The rest per block, without its component along the day effect.
        let mean = 0;
        if (blocks.length > 1)
          for (const i of blocks) {
            const z = blockPool[Math.floor(this.random() * blockPool.length)]!;
            e[i] = z * sd[i]!;
            mean += (p[i]! * e[i]) / (sd[i]! * sd[i]!);
          }
        mean /= info[d]!;
        const at = d * n;
        const shared = effect * keep[d]!;
        for (let j = 0; j < n; j++) out[at + j] = shared * along[at + j]!;
        if (blocks.length > 1)
          for (const i of blocks) {
            const rest = e[i]! - mean * p[i]!;
            for (let j = 0; j < n; j++)
              out[at + j]! += scaled[i * n + j]! * rest;
          }
      }
      return out;
    };
  }

  /**
   * The observed gains of a fit, and a test of any gain against the largest one
   * that noise gives. The noise is that of a fit with tentative breaks, so that
   * a real change does not count as noise.
   */
  open(
    fit: Fit,
    thetaOf: (day: number) => number[],
    paramCells: number[][],
    variables: ScanVariable[],
  ) {
    const { row } = this;
    const prepared = prepare(row, fit, thetaOf, paramCells, variables);
    const gains: { param: Param; gain: number }[] = [];
    scan(row, fit, prepared, this.moments(thetaOf), (v, start, gain) =>
      gains.push({ param: { variable: variables[v]!.variable, start }, gain }),
    );
    return {
      gains,
      /** Draws until the largest gain is judged; the result gives p of any gain. */
      test: (highest: number, noise: Noise): ((value: number) => number) => {
        const draw = this.simulator(thetaOf, noise);
        const draws: number[] = [];
        let reached = 0;
        while (draws.length < MAX_SIMULATIONS && reached < STOP_REACHED) {
          const s = scan(row, fit, prepared, draw());
          draws.push(s);
          if (s >= highest) reached++;
          if (
            !reached &&
            draws.length >= SURE_DRAWS &&
            draws.length % TAIL_CHECK_EVERY === 0 &&
            gumbelTail(draws, highest) < SURE_TAIL
          )
            break;
        }
        const done = draws.length;
        // Besag and Clifford: k/n when stopped at k, else (k + 1)/(n + 1).
        return (value) => {
          const k = draws.filter((s) => s >= value).length;
          if (k === 0)
            return Math.min(1 / (done + 1), gumbelTail(draws, value));
          return reached >= STOP_REACHED ? k / done : (k + 1) / (done + 1);
        };
      },
    };
  }
}

/** P(S >= value) for a Gumbel distribution with the mean and spread of the draws. */
function gumbelTail(draws: number[], value: number): number {
  const mean = draws.reduce((a, b) => a + b, 0) / draws.length;
  const variance =
    draws.reduce((a, b) => a + (b - mean) ** 2, 0) / (draws.length - 1);
  const scale = Math.sqrt((6 * variance) / Math.PI ** 2);
  return -Math.expm1(-Math.exp(-(value - mean) / scale - 0.5772156649));
}
