// @vitest-environment jsdom
import { act } from "preact/test-utils";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { ownedRoots } from "../test-support/preactAct";
import { formatClockTime } from "../time";
import { Timestamp } from "./Timestamp";

describe("Timestamp", () => {
  const roots = ownedRoots();
  let hidden = false;

  beforeEach(() => {
    vi.useFakeTimers();
    hidden = false;
    Object.defineProperty(document, "hidden", {
      configurable: true,
      get: () => hidden,
    });
  });

  afterEach(() => {
    vi.useRealTimers();
    vi.restoreAllMocks();
  });

  it("updates at exact relative-time boundaries without polling every second", async () => {
    const start = new Date(2026, 11, 18, 9, 0, 0).getTime();
    vi.setSystemTime(start);
    const target = start + 3_600_000;
    const setTimeoutSpy = vi.spyOn(globalThis, "setTimeout");
    const host = roots.create();

    await act(() => {
      roots.render(<Timestamp ms={target} />, host);
    });
    const time = host.querySelector("time")!;
    expect(time.textContent).toBe(`${formatClockTime(target, start)} (in 1h)`);
    expect(time.dateTime).toBe(new Date(target).toISOString());
    expect(time.title).toBe(new Date(target).toLocaleString());
    expect(setTimeoutSpy).toHaveBeenCalledTimes(1);

    // 30s + 1ms crosses 59.5m -> "in 59m" in a single timer tick.
    await act(() => {
      vi.advanceTimersByTime(30_001);
    });
    expect(time.textContent).toBe(
      `${formatClockTime(target, start + 30_001)} (in 59m)`,
    );
    expect(setTimeoutSpy).toHaveBeenCalledTimes(2);
  });

  it("flips from date+time to same-day short time at local midnight", async () => {
    const start = new Date(2026, 11, 18, 23, 59, 0).getTime();
    vi.setSystemTime(start);
    const target = new Date(2026, 11, 19, 9, 0, 0).getTime();
    const host = roots.create();

    await act(() => {
      roots.render(<Timestamp ms={target} />, host);
    });
    const time = host.querySelector("time")!;
    expect(time.textContent).toContain(formatClockTime(target, start));

    await act(() => {
      vi.advanceTimersByTime(60_000);
    });
    expect(time.textContent).toContain(formatClockTime(target, start + 60_000));
    expect(formatClockTime(target, start + 60_000)).not.toBe(
      formatClockTime(target, start),
    );
  });

  it("pauses timers while hidden and refreshes immediately when visible again", async () => {
    const start = new Date(2026, 11, 18, 9, 0, 0).getTime();
    vi.setSystemTime(start);
    const target = start - 30_000;
    const host = roots.create();

    await act(() => {
      roots.render(<Timestamp ms={target} />, host);
    });
    const time = host.querySelector("time")!;
    expect(time.textContent).toContain("(just now)");
    expect(vi.getTimerCount()).toBe(1);

    await act(() => {
      hidden = true;
      document.dispatchEvent(new Event("visibilitychange"));
    });
    expect(vi.getTimerCount()).toBe(0);

    await act(() => {
      vi.setSystemTime(start + 10 * 60_000);
      hidden = false;
      document.dispatchEvent(new Event("visibilitychange"));
    });
    expect(time.textContent).toContain("(10m ago)");
    expect(vi.getTimerCount()).toBe(1);
  });

  it("reads the current time when ms updates to a newer instant", async () => {
    const start = new Date(2026, 11, 18, 9, 0, 0).getTime();
    vi.setSystemTime(start);
    const host = roots.create();

    await act(() => {
      roots.render(<Timestamp ms={start} />, host);
    });
    const time = host.querySelector("time")!;
    expect(time.textContent).toContain("(just now)");

    const later = start + 3_000;
    await act(() => {
      vi.setSystemTime(later);
      roots.render(<Timestamp ms={later} />, host);
    });
    expect(time.textContent).toContain("(just now)");
  });
});
