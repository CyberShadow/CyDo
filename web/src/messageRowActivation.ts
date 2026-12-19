import { createContext, type RefObject } from "preact";
import { useLayoutEffect, useMemo } from "preact/hooks";

export type UnitHandle = { top: HTMLElement | null };

export type BoxRegistration = {
  unregister(): void;
};

type Box = {
  unit: UnitHandle;
  inView(value: boolean): void;
  forced(value: boolean): void;
};

export type RowActivation = {
  register(
    element: HTMLElement,
    unit: UnitHandle,
    topLevel: boolean,
    callbacks: Pick<Box, "inView" | "forced">,
  ): BoxRegistration;
};

export const RowActivationContext = createContext<RowActivation | null>(null);
export const ActivationUnitContext = createContext<UnitHandle | null>(null);

function createActivation() {
  const boxes = new Map<HTMLElement, Box>();
  let near: IntersectionObserver | undefined;
  let inView: IntersectionObserver | undefined;

  const activation: RowActivation = {
    register(element, unit, topLevel, callbacks) {
      boxes.set(element, { unit, ...callbacks });
      if (topLevel) unit.top = element;
      near?.observe(element);
      inView?.observe(element);
      return {
        unregister() {
          boxes.delete(element);
          near?.unobserve(element);
          inView?.unobserve(element);
          if (topLevel) unit.top = null;
        },
      };
    },
  };

  function connect(root: HTMLElement) {
    near = new IntersectionObserver(
      (entries) => {
        for (const { target, isIntersecting } of entries) {
          const box = boxes.get(target as HTMLElement);
          if (!box || target.hasAttribute("data-forced") === isIntersecting)
            continue;
          target.toggleAttribute("data-forced", isIntersecting);
          box.forced(isIntersecting);
        }
      },
      { root, rootMargin: "150% 0px" },
    );
    inView = new IntersectionObserver(
      (entries) => {
        for (const { target, isIntersecting } of entries)
          boxes.get(target as HTMLElement)?.inView(isIntersecting);
      },
      { root, rootMargin: "50% 0px" },
    );
    for (const element of boxes.keys()) {
      near.observe(element);
      inView.observe(element);
    }

    return () => {
      near!.disconnect();
      inView!.disconnect();
      near = undefined;
      inView = undefined;
    };
  }

  return { activation, connect };
}

export function useRowActivation(root: RefObject<HTMLElement>): RowActivation {
  const { activation, connect } = useMemo(createActivation, []);
  useLayoutEffect(() => connect(root.current!), [root, connect]);
  return activation;
}
