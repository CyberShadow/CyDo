/**
 * The evidence of one plan limit as the fit sees it: blocks of the days that
 * carry evidence, with tokens in MTok per model and token kind, and the
 * weighted normal equations of each day.
 */
import type {
  UsageCapacityDay,
  UsageCapacityTokens,
} from "../generated/protocol";
import { zeros, type Matrix } from "./linalg";

export const KINDS = ["input", "cacheRead", "cacheWrite", "output"] as const;
export type TokenKind = (typeof KINDS)[number];

/** A model needs this many active days to get its own factor. */
const MIN_ACTIVE_DAYS = 3;
/** A model is active on a day with more than this share of its tokens. */
const ACTIVE_SHARE = 0.03;

export interface Block {
  day: number;
  rise: number;
  /** MTok, indexed by model * KINDS.length + kind. */
  tokens: number[];
}

export function dayTokenCount(day: UsageCapacityDay): number {
  let sum = 0;
  for (const block of day.blocks)
    for (const tokens of block.tokens)
      for (const kind of KINDS) sum += tokens[kind];
  return sum;
}

/** A day of the response with its rise and tokens summed. */
export function summarize(day: UsageCapacityDay) {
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

/** Suspect days and days without tokens are no evidence. */
export function isFitDay(day: UsageCapacityDay): boolean {
  return !day.suspect && dayTokenCount(day) > 0;
}

function sum(values: number[]): number {
  return values.reduce((a, b) => a + b, 0);
}

export class FitRow {
  /** Calendar day numbers, counted from the first day. */
  readonly days: number[];
  /** Models with their own factor, the dominant one first. */
  readonly models: string[];
  /** The reference kind: input or cache write, whichever has more tokens. */
  readonly ref: number;
  readonly cells: number;
  readonly blocks: Block[];
  /** Per day. */
  readonly rise: number[];
  /** Per day and cell. */
  readonly tokens: Matrix;
  /** Per day and model. */
  readonly active: boolean[][];
  /** Total tokens per cell. */
  readonly totals: number[];
  /** Per day, weighted by the noise model: X'X/v, X'y/v and y'y/v. */
  gram: Matrix[] = [];
  moment: Matrix = [];
  square: number[] = [];

  constructor(wireDays: UsageCapacityDay[]) {
    const fitDays = wireDays.filter(isFitDay);
    const first = fitDays[0]!.start;
    // Local days last 23 to 25 hours around clock changes.
    this.days = fitDays.map((day) => Math.round((day.start - first) / 86400));

    const shares = new Map<string, number>();
    for (const day of fitDays)
      for (const block of day.blocks)
        for (const tokens of block.tokens)
          shares.set(
            tokens.model,
            (shares.get(tokens.model) ?? 0) +
              sum(KINDS.map((kind) => tokens[kind])),
          );
    const all = [...shares.keys()]
      .filter((model) => shares.get(model)! > 0)
      .sort((a, b) => shares.get(b)! - shares.get(a)!);
    const activeDays = (model: string) =>
      fitDays.filter((day) => {
        let own = 0;
        for (const block of day.blocks)
          for (const tokens of block.tokens)
            if (tokens.model === model)
              own += sum(KINDS.map((kind) => tokens[kind]));
        return own > ACTIVE_SHARE * dayTokenCount(day);
      }).length;
    // A model that is rarely used counts as the dominant model.
    this.models = all.filter(
      (model, i) => i === 0 || activeDays(model) >= MIN_ACTIVE_DAYS,
    );
    this.cells = this.models.length * KINDS.length;

    this.blocks = fitDays.flatMap((day, i) =>
      day.blocks.map((block) => {
        const cells = new Array<number>(this.cells).fill(0);
        for (const tokens of block.tokens) {
          const model = Math.max(0, this.models.indexOf(tokens.model));
          KINDS.forEach((kind, k) => {
            cells[model * KINDS.length + k]! += tokens[kind] / 1e6;
          });
        }
        return { day: i, rise: block.rise, tokens: cells };
      }),
    );

    this.rise = new Array<number>(fitDays.length).fill(0);
    this.tokens = zeros(fitDays.length, this.cells);
    this.totals = new Array<number>(this.cells).fill(0);
    for (const block of this.blocks) {
      this.rise[block.day]! += block.rise;
      block.tokens.forEach((value, cell) => {
        this.tokens[block.day]![cell]! += value;
        this.totals[cell]! += value;
      });
    }
    this.active = this.tokens.map((cells) => {
      const total = sum(cells);
      return this.models.map(
        (_, m) =>
          sum(cells.slice(m * KINDS.length, (m + 1) * KINDS.length)) >
          ACTIVE_SHARE * total,
      );
    });
    this.ref = this.kindTotal(0) > this.kindTotal(2) ? 0 : 2;
    this.setNoise(null);
  }

  kindTotal(kind: number): number {
    return sum(
      this.models.map((_, m) => this.totals[m * KINDS.length + kind]!),
    );
  }

  /**
   * Chooses the variance of a block's rise, 1/6 + b p + (s p)^2 around the
   * predicted rise p, and rebuilds the equations with it. Without predictions,
   * p is the block's share of the rise within 3 days either side.
   */
  setNoise(predicted: number[] | null): void {
    const blockTokens = this.blocks.map((block) => sum(block.tokens));
    const rates = this.days.map((day) => {
      let rise = 0;
      let tokens = 0;
      this.blocks.forEach((block, i) => {
        if (Math.abs(this.days[block.day]! - day) > 3) return;
        rise += block.rise;
        tokens += blockTokens[i]!;
      });
      return rise / tokens;
    });
    const p = this.blocks.map((block, i) =>
      Math.max(
        predicted ? predicted[i]! : blockTokens[i]! * rates[block.day]!,
        0.02,
      ),
    );
    let best = { likelihood: Infinity, variance: [] as number[] };
    for (const b of [0, 0.05, 0.1, 0.2, 0.4, 0.8, 1.5])
      for (const s of [0, 0.05, 0.1, 0.2, 0.3, 0.5]) {
        const variance = p.map((value) => 1 / 6 + b * value + (s * value) ** 2);
        let likelihood = 0;
        this.blocks.forEach((block, i) => {
          const v = variance[i]!;
          likelihood +=
            Math.log(v) + 5 * Math.log(1 + (block.rise - p[i]!) ** 2 / v / 4);
        });
        if (likelihood < best.likelihood) best = { likelihood, variance };
      }

    this.gram = this.days.map(() => zeros(this.cells, this.cells));
    this.moment = zeros(this.days.length, this.cells);
    this.square = new Array<number>(this.days.length).fill(0);
    this.blocks.forEach((block, i) => {
      const v = best.variance[i]!;
      const gram = this.gram[block.day]!;
      block.tokens.forEach((value, a) => {
        if (!value) return;
        this.moment[block.day]![a]! += (value * block.rise) / v;
        block.tokens.forEach((other, c) => {
          gram[a]![c]! += (value * other) / v;
        });
      });
      this.square[block.day]! += block.rise ** 2 / v;
    });
  }
}
