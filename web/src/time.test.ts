import { describe, expect, it } from "vitest";
import {
  formatClockTime,
  formatDuration,
  formatRelativeTime,
  msUntilNextMidnight,
} from "./time";

describe("formatDuration", () => {
  it.each([
    [0, "0s"],
    [30, "30s"],
    [60, "1m"],
    [90, "1m 30s"],
    [300, "5m"],
    [3_600, "1h"],
    [5_400, "1h 30m"],
    [86_400, "1d"],
    [90_000, "1d 1h"],
  ])("formats %d seconds as %s", (seconds, expected) => {
    expect(formatDuration(seconds)).toBe(expected);
  });
});

describe("formatClockTime", () => {
  it("omits the date on the same local calendar day and includes it on other days", () => {
    const now = new Date(2026, 11, 18, 9, 30, 0).getTime();
    const sameDay = new Date(2026, 11, 18, 10, 45, 0).getTime();
    const nextDay = new Date(2026, 11, 19, 9, 30, 0).getTime();
    const nextYear = new Date(2027, 0, 2, 9, 30, 0).getTime();

    expect(formatClockTime(sameDay, now)).toBe(
      new Intl.DateTimeFormat(undefined, { timeStyle: "short" }).format(
        sameDay,
      ),
    );
    expect(formatClockTime(nextDay, now)).toBe(
      new Intl.DateTimeFormat(undefined, {
        month: "short",
        day: "numeric",
        hour: "numeric",
        minute: "numeric",
      }).format(nextDay),
    );
    expect(formatClockTime(nextYear, now)).toBe(
      new Intl.DateTimeFormat(undefined, {
        year: "numeric",
        month: "short",
        day: "numeric",
        hour: "numeric",
        minute: "numeric",
      }).format(nextYear),
    );
  });

  it("computes the exact delay until local midnight", () => {
    const now = new Date(2026, 11, 18, 23, 59, 30, 250).getTime();
    const delay = msUntilNextMidnight(now);
    expect(delay).toBe(29_750);
    expect(new Date(now + delay).getDate()).toBe(19);
    expect(new Date(now + delay - 1).getDate()).toBe(18);
  });
});

describe("formatRelativeTime", () => {
  const now = Date.UTC(2026, 11, 18, 12, 0, 0);

  it("formats past and future instants across units", () => {
    const rtf = new Intl.RelativeTimeFormat(undefined, {
      style: "narrow",
      numeric: "always",
    });
    expect(formatRelativeTime(now, now).text).toBe("just now");
    expect(formatRelativeTime(now - 45_000, now).text).toBe("just now");
    expect(formatRelativeTime(now - 60_000, now).text).toBe(
      rtf.format(-1, "minute"),
    );
    expect(formatRelativeTime(now - 3_600_000, now).text).toBe(
      rtf.format(-1, "hour"),
    );
    expect(formatRelativeTime(now - 2 * 86_400_000, now).text).toBe(
      rtf.format(-2, "day"),
    );
    expect(formatRelativeTime(now + 45_000, now).text).toBe(
      rtf.format(45, "second"),
    );
    expect(formatRelativeTime(now + 60_000, now).text).toBe(
      rtf.format(1, "minute"),
    );
    expect(formatRelativeTime(now + 3_599_500, now).text).toBe(
      rtf.format(1, "hour"),
    );
    expect(formatRelativeTime(now + 86_399_500, now).text).toBe(
      rtf.format(1, "day"),
    );
  });

  it("schedules nextChangeInMs at the exact millisecond the rendered label changes", () => {
    const deltas = [
      -3 * 86_400_000,
      -86_400_000,
      -3_600_000 - 12_345,
      -120_000,
      -60_000,
      -59_999,
      -1,
      0,
      1,
      1_000,
      1_500,
      59_000,
      59_001,
      60_000,
      89_999,
      90_000,
      3_569_999,
      3_570_000,
      3_600_000,
      84_599_999,
      84_600_000,
      86_400_000,
      5 * 86_400_000,
    ];
    for (const delta of deltas) {
      const target = now + delta;
      const before = formatRelativeTime(target, now);
      expect(before.nextChangeInMs).toBeGreaterThanOrEqual(1);
      expect(
        formatRelativeTime(target, now + before.nextChangeInMs - 1).text,
      ).toBe(before.text);
      expect(
        formatRelativeTime(target, now + before.nextChangeInMs).text,
      ).not.toBe(before.text);
    }
  });
});
