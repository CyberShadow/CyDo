import { useEffect, useState } from "preact/hooks";
import {
  MAX_TIMEOUT_MS,
  formatClockTime,
  formatRelativeTime,
  msUntilNextMidnight,
} from "../time";

/**
 * Render an instant as same-day short time (or date + time on another day)
 * followed by a live relative time in parentheses. Schedules a single timeout
 * for the exact next boundary and pauses while the document is hidden.
 */
export function Timestamp({ ms }: { ms: number }) {
  const [tick, setTick] = useState(0);

  useEffect(() => {
    let timer: ReturnType<typeof setTimeout> | undefined;
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const schedule = () => {
      clear();
      if (document.hidden) return;
      const current = Date.now();
      const { nextChangeInMs } = formatRelativeTime(ms, current);
      const delay = Math.min(
        nextChangeInMs,
        msUntilNextMidnight(current),
        MAX_TIMEOUT_MS,
      );
      timer = setTimeout(() => {
        timer = undefined;
        setTick((n) => n + 1);
      }, delay);
    };
    const onVisibilityChange = () => {
      if (document.hidden) {
        clear();
      } else {
        setTick((n) => n + 1);
      }
    };
    schedule();
    document.addEventListener("visibilitychange", onVisibilityChange);
    return () => {
      clear();
      document.removeEventListener("visibilitychange", onVisibilityChange);
    };
  }, [ms, tick]);

  const now = Date.now();
  const date = new Date(ms);
  const clock = formatClockTime(ms, now);
  const { text: relative } = formatRelativeTime(ms, now);
  return (
    <time dateTime={date.toISOString()} title={date.toLocaleString()}>
      {clock} ({relative})
    </time>
  );
}
