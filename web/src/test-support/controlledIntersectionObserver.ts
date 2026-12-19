import { vi } from "vitest";

type Deliver = (isIntersecting: boolean, time?: number) => void;

export function stubIntersectionObserver(
  install: (
    key: "IntersectionObserver",
    value: unknown,
  ) => void = vi.stubGlobal,
) {
  const observed = new Map<Element, Deliver>();
  const observers: ControlledObserver[] = [];

  class ControlledObserver {
    readonly targets = new Map<Element, Deliver>();

    constructor(
      private callback: IntersectionObserverCallback,
      readonly options: IntersectionObserverInit = {},
    ) {
      observers.push(this);
    }

    observe(target: Element) {
      this.targets.set(target, (isIntersecting, time = performance.now()) => {
        this.callback(
          [{ target, isIntersecting, time } as IntersectionObserverEntry],
          this as unknown as IntersectionObserver,
        );
      });
      if (!observed.has(target)) {
        observed.set(target, (isIntersecting, time) => {
          for (const observer of observers) {
            observer.targets.get(target)?.(isIntersecting, time);
          }
        });
      }
    }

    unobserve(target: Element) {
      this.targets.delete(target);
      if (!observers.some((observer) => observer.targets.has(target))) {
        observed.delete(target);
      }
    }

    disconnect() {
      for (const target of this.targets.keys()) this.unobserve(target);
    }
  }

  install("IntersectionObserver", ControlledObserver);
  return Object.assign(observed, {
    observers,
    deliverByRootMargin(
      rootMargin: string,
      target: Element,
      isIntersecting: boolean,
      time?: number,
    ) {
      for (const observer of observers) {
        if (observer.options.rootMargin === rootMargin) {
          observer.targets.get(target)?.(isIntersecting, time);
        }
      }
    },
  });
}
