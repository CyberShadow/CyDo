import { createContext } from "preact";
import {
  useCallback,
  useContext,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "preact/hooks";

import type { UiConfig } from "./protocol";

// Browsers take a signed 32-bit delay. Longer waits are rechecked on wakeup.
const MAX_TIMER_DELAY_MS = 2 ** 31 - 1;
const PANE_INTERACTION_EVENTS = [
  "keydown",
  "pointerdown",
  "pointermove",
  "wheel",
  "input",
];

export function nextMountedPanes(
  previous: readonly string[],
  visited: string,
  isEligible: (uuid: string) => boolean,
): readonly string[] {
  const next = [
    visited,
    ...previous.filter((uuid) => uuid !== visited && isEligible(uuid)),
  ];
  return next.length === previous.length &&
    next.every((uuid, index) => uuid === previous[index])
    ? previous
    : next;
}

export class PaneRetention {
  private scrolledUp = new Set<string>();
  private holds = new Map<string, { count: number }>();
  private releaseListener?: (uuid: string) => void;

  setScrolledUp(uuid: string, up: boolean) {
    if (up) this.scrolledUp.add(uuid);
    else if (this.scrolledUp.delete(uuid) && !this.retained(uuid))
      this.releaseListener?.(uuid);
  }

  onRelease(listener: (uuid: string) => void) {
    this.releaseListener = listener;
    return () => {
      this.releaseListener = undefined;
    };
  }

  hold(uuid: string) {
    const counter = this.holds.get(uuid) ?? { count: 0 };
    this.holds.set(uuid, counter);
    counter.count++;
    return () => {
      counter.count--;
      if (this.holds.get(uuid) === counter && !this.retained(uuid))
        this.releaseListener?.(uuid);
    };
  }

  forget(uuid: string) {
    this.scrolledUp.delete(uuid);
    this.holds.delete(uuid);
  }

  isScrolledUp(uuid: string) {
    return this.scrolledUp.has(uuid);
  }

  retained(uuid: string) {
    return this.isScrolledUp(uuid) || (this.holds.get(uuid)?.count ?? 0) > 0;
  }
}

export const PaneContext = createContext<{
  reportScroll: (up: boolean) => void;
  hold: () => () => void;
}>({
  reportScroll: () => {},
  hold: () => () => {},
});

export function usePaneHold(active: boolean) {
  const pane = useContext(PaneContext);
  useLayoutEffect(() => (active ? pane.hold() : undefined), [active, pane]);
}

const scheduleIdle: (callback: () => void) => () => void =
  typeof globalThis.requestIdleCallback === "function"
    ? (callback) => {
        const id = requestIdleCallback(callback);
        return () => {
          cancelIdleCallback(id);
        };
      }
    : (callback) => {
        const id = setTimeout(callback, 0);
        return () => {
          clearTimeout(id);
        };
      };

export function useMountedPanes(
  activeUuid: string | null,
  browserUuid: string | null,
  isEligible: (uuid: string) => boolean,
  { performance: performanceConfig }: UiConfig,
  retention: PaneRetention,
) {
  const {
    target,
    unrender_after_ms: unrenderAfter,
    idle_delay_ms: idleDelay,
  } = performanceConfig?.rendered_tasks ?? {};
  const [mounted, setMounted] = useState<readonly string[]>([]);
  const [evicted, setEvicted] = useState<ReadonlySet<string>>(() => new Set());
  const [lastVisits] = useState(() => new Map<string, number>());
  const previousActive = useRef<readonly string[]>([]);
  const eligibility = useRef(isEligible);
  const mountedSet = useMemo(() => new Set(mounted), [mounted]);

  // Publish the current host contents without resetting pending work when an
  // unrelated task changes the index.
  useLayoutEffect(() => {
    eligibility.current = isEligible;
    const activeUuids = [browserUuid, activeUuid].filter(
      (uuid) => uuid !== null,
    );
    const now = performance.now();
    for (const uuid of activeUuids) {
      if (!previousActive.current.includes(uuid)) lastVisits.set(uuid, now);
    }
    for (const uuid of previousActive.current) {
      if (!activeUuids.includes(uuid)) lastVisits.set(uuid, now);
    }
    previousActive.current = activeUuids;
    for (const uuid of lastVisits.keys()) {
      if (!isEligible(uuid)) lastVisits.delete(uuid);
    }
    setEvicted((previous) => {
      const eligible = [...previous].filter(isEligible);
      return eligible.length === previous.size ? previous : new Set(eligible);
    });
    setMounted((previous) => {
      let next = previous;
      for (const uuid of activeUuids) {
        if (!evicted.has(uuid)) next = nextMountedPanes(next, uuid, isEligible);
      }
      const eligible = next.filter(isEligible);
      return eligible.length === previous.length &&
        eligible.every((uuid, index) => uuid === previous[index])
        ? previous
        : eligible;
    });
  });

  const finishRemount = useCallback((uuid: string) => {
    setEvicted((previous) => {
      const next = new Set(previous);
      next.delete(uuid);
      return next;
    });
  }, []);

  const lastInteraction = useRef(-Infinity);
  useLayoutEffect(() => {
    const recordInteraction = (event: Event) => {
      if (event.type === "pointermove" && !(event as PointerEvent).buttons)
        return;
      lastInteraction.current = performance.now();
    };
    for (const event of PANE_INTERACTION_EVENTS) {
      window.addEventListener(event, recordInteraction, {
        capture: true,
        passive: true,
      });
    }
    return () => {
      for (const event of PANE_INTERACTION_EVENTS) {
        window.removeEventListener(event, recordInteraction, true);
      }
    };
  }, []);

  useLayoutEffect(() => {
    if (
      target === undefined ||
      unrenderAfter === undefined ||
      idleDelay === undefined ||
      mounted.length <= target
    )
      return;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let cancelIdle: (() => void) | undefined;
    const oldestCandidate = () => {
      const eligible = mounted.filter(eligibility.current);
      if (eligible.length <= target) return undefined;
      for (let index = eligible.length - 1; index >= 0; index--) {
        const uuid = eligible[index]!;
        if (
          uuid !== activeUuid &&
          uuid !== browserUuid &&
          !retention.retained(uuid)
        )
          return uuid;
      }
      return undefined;
    };
    function schedule(delay: number) {
      if (delay > 0) {
        timer = setTimeout(
          () => {
            cancelIdle = scheduleIdle(evict);
          },
          Math.min(delay, MAX_TIMER_DELAY_MS),
        );
      } else {
        cancelIdle = scheduleIdle(evict);
      }
    }
    const evict = () => {
      const candidate = oldestCandidate();
      if (candidate === undefined) return;
      const delay =
        Math.max(
          lastVisits.get(candidate)! + unrenderAfter,
          lastInteraction.current + idleDelay,
        ) - performance.now();
      if (delay > 0) {
        schedule(delay);
        return;
      }
      setEvicted((previous) => new Set([...previous, candidate]));
      setMounted((previous) => previous.filter((uuid) => uuid !== candidate));
    };
    function cancelPending() {
      clearTimeout(timer);
      cancelIdle?.();
    }
    const reconsider = () => {
      cancelPending();
      const candidate = oldestCandidate();
      if (candidate !== undefined) {
        schedule(
          lastVisits.get(candidate)! + unrenderAfter - performance.now(),
        );
      }
    };
    const unsubscribe = retention.onRelease((uuid) => {
      if (mounted.includes(uuid)) reconsider();
    });
    reconsider();
    return () => {
      unsubscribe();
      cancelPending();
    };
  }, [
    activeUuid,
    browserUuid,
    idleDelay,
    lastVisits,
    mounted,
    retention,
    target,
    unrenderAfter,
  ]);

  return { mountedSet, evicted, finishRemount };
}
