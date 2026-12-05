import { vi } from "vitest";

export function stubIntersectionObserver(
  install: (
    key: "IntersectionObserver",
    value: unknown,
  ) => void = vi.stubGlobal,
) {
  const observed = new Map<
    Element,
    (isIntersecting: boolean, time?: number) => void
  >();
  install(
    "IntersectionObserver",
    class {
      private targets = new Set<Element>();

      constructor(private callback: IntersectionObserverCallback) {}

      observe(target: Element) {
        this.targets.add(target);
        observed.set(target, (isIntersecting, time = performance.now()) => {
          this.callback(
            [{ target, isIntersecting, time } as IntersectionObserverEntry],
            this as unknown as IntersectionObserver,
          );
        });
      }

      unobserve(target: Element) {
        this.targets.delete(target);
        observed.delete(target);
      }

      disconnect() {
        for (const target of this.targets) observed.delete(target);
        this.targets.clear();
      }
    },
  );
  return observed;
}
