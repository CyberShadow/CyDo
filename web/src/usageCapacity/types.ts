/**
 * What the capacity fit hands to the chart. Levels and day values are in MTok
 * per 1% of the plan limit, in two units: the average token mix of the full
 * history, and raw tokens with every token counting as one.
 */
import type { UsageCapacityTokens, UsageOrigin } from "../generated/protocol";
import type { TokenKind } from "./fitRow";

/** An 80% range, lower end first. */
export type Range = [number, number];

export interface DayValue {
  value: number;
  range: Range;
}

export interface CapacityDay {
  /** Unix seconds: the local day. */
  start: number;
  end: number;
  suspect: boolean;
  origin: UsageOrigin;
  /** Percentage points of the limit used. */
  rise: number;
  /** Recorded tokens per model, as counts, not MTok. */
  tokens: UsageCapacityTokens[];
  /**
   * Null without tokens, or without a rise large enough for a finite range;
   * `averageMix` also without a level.
   */
  averageMix: DayValue | null;
  raw: DayValue | null;
}

export interface Level {
  value: number;
  /** Null until the bands are computed. */
  range: Range | null;
}

/**
 * `noTokens`: none in the whole history. `noTokensInSegment`: some elsewhere,
 * but none on the segment's fitted days.
 */
export type UnusableReason =
  | "noTokens"
  | "noTokensInSegment"
  | "notMeasurable"
  | "rangeTooWide";

/** MTok per 1% of the limit. `rangeTooWide` is only known with the bands. */
export type CostCell = Level | { unusable: UnusableReason };

export interface CostRow {
  model: string;
  cells: Record<TokenKind, CostCell>;
}

export interface CapacitySegment {
  /** Unix seconds, from the first day with fitted evidence to the next change. */
  start: number;
  end: number;
  /** Too few days with fitted evidence to be settled. */
  provisional: boolean;
  averageMix: Level;
  /** Null when the segment's fitted days used none of the limit. */
  raw: Level | null;
  costs: CostRow[];
}

export type ChangeVariable =
  | { type: "allowance" }
  | { type: "model"; model: string }
  | { type: "tokenKind"; kind: TokenKind }
  | { type: "cell"; model: string; kind: TokenKind };

export interface PossibleChange {
  /** Unix seconds: the start of the first day with the new value. */
  at: number;
  variable: ChangeVariable;
  /**
   * Relative to the value before. For the allowance, work per 1%: above 1 is
   * more. Otherwise the cost of what the variable names: above 1 is dearer.
   */
  factor: number;
  /**
   * One minus the probability that noise alone gives a change this large
   * somewhere: how sure it is that something changed, not of its name, date or
   * size.
   */
  confidence: number;
}

export interface CapacityChange extends PossibleChange {
  /** Null until the bands are computed. */
  range: Range | null;
}

export type CapacityResult =
  | {
      outcome: "fit";
      /** Every day of the response, in order. */
      days: CapacityDay[];
      segments: CapacitySegment[];
      /** In order of time. */
      changes: CapacityChange[];
      /** A further change, not certain enough to split the level. */
      possible: PossibleChange | null;
      /**
       * Models with their own factor, the dominant one first. Other models
       * count as the dominant one.
       */
      models: string[];
      /** The row whose kind ratios are used instead of the row's own. */
      borrowedFrom: { account: string; id: string; label: string } | null;
      /** Too few comparable days: day ranges show rounding only. */
      uncalibrated: boolean;
    }
  | {
      /** Too little evidence for a level. Only raw day values. */
      outcome: "notEnoughData";
      days: CapacityDay[];
      uncalibrated: true;
    };
