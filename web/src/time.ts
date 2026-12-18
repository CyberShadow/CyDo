const SECOND_MS = 1_000;
const MINUTE_MS = 60_000;
const HOUR_MS = 3_600_000;
const DAY_MS = 86_400_000;

/** Largest delay browsers accept for setTimeout without 32-bit overflow. */
export const MAX_TIMEOUT_MS = 2_147_483_647;

const shortTimeFormat = new Intl.DateTimeFormat(undefined, {
  timeStyle: "short",
});

const sameYearDateTimeFormat = new Intl.DateTimeFormat(undefined, {
  month: "short",
  day: "numeric",
  hour: "numeric",
  minute: "numeric",
});

const otherYearDateTimeFormat = new Intl.DateTimeFormat(undefined, {
  year: "numeric",
  month: "short",
  day: "numeric",
  hour: "numeric",
  minute: "numeric",
});

const relativeTimeFormat = new Intl.RelativeTimeFormat(undefined, {
  style: "narrow",
  numeric: "always",
});

/** Format a whole-second duration compactly (e.g. "30s", "5m", "1h 30m", "1d"). */
export function formatDuration(seconds: number): string {
  const total = Math.max(0, Math.round(seconds));
  if (total === 0) return "0s";
  const parts: string[] = [];
  let remaining = total;
  for (const [unit, size] of [
    ["d", 86_400],
    ["h", 3_600],
    ["m", 60],
    ["s", 1],
  ] as const) {
    if (remaining >= size) {
      const count = Math.floor(remaining / size);
      parts.push(`${count}${unit}`);
      remaining %= size;
    }
  }
  return parts.join(" ");
}

/**
 * Format an instant as a short time when on the same local calendar day as
 * nowMs, adding the date (and year when different) otherwise.
 */
export function formatClockTime(ms: number, nowMs: number): string {
  const date = new Date(ms);
  const now = new Date(nowMs);
  if (
    date.getFullYear() === now.getFullYear() &&
    date.getMonth() === now.getMonth() &&
    date.getDate() === now.getDate()
  ) {
    return shortTimeFormat.format(date);
  }
  if (date.getFullYear() === now.getFullYear()) {
    return sameYearDateTimeFormat.format(date);
  }
  return otherYearDateTimeFormat.format(date);
}

/** Milliseconds until the next local calendar midnight after nowMs. */
export function msUntilNextMidnight(nowMs: number): number {
  const next = new Date(nowMs);
  next.setHours(24, 0, 0, 0);
  return Math.max(1, next.getTime() - nowMs);
}

export interface RelativeTime {
  text: string;
  /** Exact delay in ms until the formatted text changes. */
  nextChangeInMs: number;
}

/**
 * Format ms relative to nowMs together with the exact delay until the next
 * rendered boundary so callers can schedule a single setTimeout per change.
 */
export function formatRelativeTime(ms: number, nowMs: number): RelativeTime {
  const delta = ms - nowMs;
  if (delta <= 0) {
    const elapsed = -delta;
    if (elapsed < MINUTE_MS) {
      return { text: "just now", nextChangeInMs: MINUTE_MS - elapsed };
    }
    if (elapsed < HOUR_MS) {
      const mins = Math.floor(elapsed / MINUTE_MS);
      return {
        text: relativeTimeFormat.format(-mins, "minute"),
        nextChangeInMs: (mins + 1) * MINUTE_MS - elapsed,
      };
    }
    if (elapsed < DAY_MS) {
      const hours = Math.floor(elapsed / HOUR_MS);
      return {
        text: relativeTimeFormat.format(-hours, "hour"),
        nextChangeInMs: (hours + 1) * HOUR_MS - elapsed,
      };
    }
    const days = Math.floor(elapsed / DAY_MS);
    return {
      text: relativeTimeFormat.format(-days, "day"),
      nextChangeInMs: (days + 1) * DAY_MS - elapsed,
    };
  }

  if (delta <= 59 * SECOND_MS) {
    const secs = Math.ceil(delta / SECOND_MS);
    return {
      text: relativeTimeFormat.format(secs, "second"),
      nextChangeInMs: delta - (secs - 1) * SECOND_MS,
    };
  }
  if (delta < 59.5 * MINUTE_MS) {
    const mins = Math.max(1, Math.floor((delta + MINUTE_MS / 2) / MINUTE_MS));
    const nextChangeInMs =
      mins === 1
        ? delta - 59 * SECOND_MS
        : delta - ((mins - 0.5) * MINUTE_MS - 1);
    return {
      text: relativeTimeFormat.format(mins, "minute"),
      nextChangeInMs,
    };
  }
  if (delta < 23.5 * HOUR_MS) {
    const hours = Math.floor((delta + HOUR_MS / 2) / HOUR_MS);
    const nextChangeInMs =
      hours === 1
        ? delta - (59.5 * MINUTE_MS - 1)
        : delta - ((hours - 0.5) * HOUR_MS - 1);
    return {
      text: relativeTimeFormat.format(hours, "hour"),
      nextChangeInMs,
    };
  }
  const days = Math.floor((delta + DAY_MS / 2) / DAY_MS);
  const nextChangeInMs =
    days === 1
      ? delta - (23.5 * HOUR_MS - 1)
      : delta - ((days - 0.5) * DAY_MS - 1);
  return {
    text: relativeTimeFormat.format(days, "day"),
    nextChangeInMs,
  };
}
