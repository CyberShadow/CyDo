/** Shapes the capacity fit for the "Work per 1% of plan used" chart. */
import type { UsageCapacityResponse } from "./generated/protocol";
import { stretchOf } from "./usageCapacity/fit";
import { KINDS, summarize, type TokenKind } from "./usageCapacity/fitRow";
import type {
  CapacityDay,
  CapacityResult,
  CapacitySegment,
  ChangeVariable,
  PossibleChange,
  Range,
  UnusableReason,
} from "./usageCapacity/types";

export type CapacityUnit = "averageMix" | "raw";

export interface ShownValue {
  value: number;
  /** Null when only the failed fit's raw value is left. */
  range: Range | null;
}

export type ShownDay = Omit<CapacityDay, "averageMix" | "raw"> & {
  averageMix: ShownValue | null;
  raw: ShownValue | null;
};

/** What the chart draws: a fit, or the response's own days if it failed. */
export type CapacityView =
  | CapacityResult
  | { outcome: "failed"; days: ShownDay[] };

const DAY = 86_400;
const Z80 = 1.2816;
/** The level line breaks across more than this many days without evidence. */
const MAX_GAP_DAYS = 7;
/** Days with a wider range than this do not stretch the scale. */
const MAX_SCALED_SPREAD = 0.35;
/** Room above the data for the change labels. */
const HEADROOM = 1.25;

/** The raw daily values of a response, for when its fit failed. */
export function failedView(response: UsageCapacityResponse): CapacityView {
  return {
    outcome: "failed",
    days: response.row.days.map((day) => {
      const { rise, tokens } = summarize(day);
      let count = 0;
      for (const model of tokens)
        for (const kind of KINDS) count += model[kind];
      return {
        start: day.start,
        end: day.end,
        suspect: day.suspect,
        origin: day.origin,
        rise,
        tokens,
        averageMix: null,
        raw:
          rise > 0 && count > 0
            ? { value: count / 1e6 / rise, range: null }
            : null,
      };
    }),
  };
}

/**
 * The request's `utcOffsets`: the browser's offset at `from`, then each change
 * of it up to `to`, in Unix seconds.
 */
export function utcOffsets(from: number, to: number): string {
  const offset = (time: number) =>
    -new Date(time * 1000).getTimezoneOffset() * 60;
  let current = offset(from);
  const entries = [`${from}:${current}`];
  for (let day = from; day < to; day += DAY) {
    const next = offset(day + DAY);
    if (next === current) continue;
    let low = day;
    let high = day + DAY;
    while (high - low > 1) {
      const middle = Math.floor((low + high) / 2);
      if (offset(middle) === current) low = middle;
      else high = middle;
    }
    entries.push(`${high}:${next}`);
    current = next;
  }
  return entries.join(",");
}

export const kindNames: Record<TokenKind, string> = {
  input: "Input",
  cacheRead: "Cache read",
  cacheWrite: "Cache write",
  output: "Output",
};

/** Model keys that are a plain word are families, written as names. */
export function modelName(model: string): string {
  if (!model) return "Unknown model";
  return /^[a-z]+$/.test(model)
    ? model[0]!.toUpperCase() + model.slice(1)
    : model;
}

export const unusableReasons: Record<UnusableReason, string> = {
  noTokens: "No tokens of this kind on the days used for the fit",
  noTokensInSegment:
    "No tokens of this kind on this period's days used for the fit",
  notMeasurable: "Too little data to measure this cost",
  rangeTooWide: "Too uncertain: the 80% range spans more than 4×",
};

export const numberFormat = new Intl.NumberFormat(undefined, {
  maximumSignificantDigits: 3,
});

const factorFormat = new Intl.NumberFormat(undefined, {
  maximumFractionDigits: 2,
});

export const formatFactor = (factor: number) =>
  `×${factorFormat.format(factor)}`;

export function formatRange([low, high]: Range): string {
  return `${numberFormat.format(low)}–${numberFormat.format(high)}`;
}

/** The allowance is work per 1%; every other variable is a cost. */
function changeSubject(variable: ChangeVariable): string {
  switch (variable.type) {
    case "allowance":
      return "Allowance";
    case "model":
      return `${modelName(variable.model)} cost`;
    case "tokenKind":
      return `${kindNames[variable.kind]} cost`;
    case "cell":
      return `${modelName(variable.model)} ${kindNames[variable.kind].toLowerCase()} cost`;
  }
}

export function changeLabel({ variable, factor }: PossibleChange): string {
  return `${changeSubject(variable)} ${formatFactor(factor)}`;
}

const confidenceFormat = new Intl.NumberFormat(undefined, {
  style: "percent",
  maximumFractionDigits: 1,
});

/**
 * Rounded down, so that it never reads as more than it is: to tenths of a
 * percent from 99% on. Beyond 99.9% the test's tail estimate is too optimistic
 * to tell apart.
 */
export function formatConfidence(confidence: number): string {
  if (confidence > 0.999) return `over ${confidenceFormat.format(0.999)}`;
  const steps = confidence >= 0.99 ? 1000 : 100;
  return confidenceFormat.format(Math.floor(confidence * steps) / steps);
}

export function possibleChangeLabel({
  variable,
  factor,
  confidence,
}: PossibleChange): string {
  const subject = changeSubject(variable);
  // A model's name keeps its capital inside the sentence.
  const named =
    variable.type === "allowance" || variable.type === "tokenKind"
      ? subject[0]!.toLowerCase() + subject.slice(1)
      : subject;
  return `Possible change: ${named} ${formatFactor(factor)}, ${formatConfidence(confidence)}`;
}

/** The log standard deviation behind a day's 80% range. */
export function spread({ value, range }: { value: number; range: Range }) {
  return Math.log(range[1] / value) / Z80;
}

/** Evidence of a level: a day the fit uses. */
function isEvidence(day: ShownDay): boolean {
  return (
    !day.suspect &&
    day.tokens.some((model) => KINDS.some((kind) => model[kind] > 0))
  );
}

/** The period of a day, as the fit assigns it. */
export function periodOf(
  segments: CapacitySegment[],
  day: ShownDay,
): CapacitySegment {
  return segments[
    stretchOf(
      segments.map(({ start }) => start),
      day.start,
    )
  ]!;
}

/** A stretch of the level line. */
export interface LevelRun {
  start: number;
  end: number;
  value: number;
  range: Range | null;
  /** The line continues into the next run, stepping to its value. */
  joinsNext: boolean;
}

export function levelRuns(view: CapacityView, unit: CapacityUnit): LevelRun[] {
  if (view.outcome !== "fit") return [];
  const stretches: { segment: CapacitySegment; start: number; end: number }[] =
    [];
  const gapDays = (from: number, to: number) => Math.round((to - from) / DAY);
  for (const day of view.days.filter(isEvidence)) {
    const segment = periodOf(view.segments, day);
    const last = stretches.at(-1);
    if (
      last?.segment === segment &&
      gapDays(last.end, day.start) <= MAX_GAP_DAYS
    )
      last.end = day.end;
    else stretches.push({ segment, start: day.start, end: day.end });
  }
  return stretches.flatMap((stretch, i) => {
    const { segment } = stretch;
    const level = segment[unit];
    if (!level) return [];
    const next = stretches[i + 1];
    const joinsNext =
      !!next &&
      gapDays(stretch.end, next.start) <= MAX_GAP_DAYS &&
      !!next.segment[unit];
    return [
      {
        start: stretch.start,
        end: joinsNext ? next.start : stretch.end,
        value: level.value,
        range: level.range,
        joinsNext,
      },
    ];
  });
}

/**
 * The top of the value scale. It uses nothing that only comes with the bands,
 * so the scale does not move when they arrive.
 */
export function scaleTop(view: CapacityView, unit: CapacityUnit): number {
  const days = view.days.filter((day) => !day.suspect);
  const values = days.flatMap((day) => {
    const shown = day[unit];
    if (!shown) return [];
    if (!shown.range) return [shown.value];
    return spread({ value: shown.value, range: shown.range }) <
      MAX_SCALED_SPREAD
      ? [shown.range[1]]
      : [];
  });
  if (!values.length)
    values.push(...days.flatMap((day) => day[unit]?.value ?? []));
  if (view.outcome === "fit")
    values.push(
      ...view.segments.flatMap((segment) => segment[unit]?.value ?? []),
    );
  return values.length ? Math.max(...values) * HEADROOM : 1;
}
