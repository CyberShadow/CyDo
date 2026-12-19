// @vitest-environment jsdom
import { createRef } from "preact";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import {
  useRowActivation,
  type RowActivation,
  type UnitHandle,
} from "./messageRowActivation";
import { stubIntersectionObserver } from "./test-support/controlledIntersectionObserver";
import { ownedRoots } from "./test-support/preactAct";

const roots = ownedRoots();
let intersections: ReturnType<typeof stubIntersectionObserver>;

beforeEach(() => {
  intersections = stubIntersectionObserver();
});
afterEach(() => vi.unstubAllGlobals());

function callbacks() {
  return { inView: vi.fn(), forced: vi.fn() };
}

function mountActivation(beforeConnect?: (activation: RowActivation) => void) {
  const root = roots.create();
  const containerRef = createRef<HTMLDivElement>();
  let activation!: RowActivation;
  function Owner() {
    activation = useRowActivation(containerRef);
    return (
      <div ref={containerRef}>
        <div
          ref={(element) => {
            if (element) beforeConnect?.(activation);
          }}
        />
      </div>
    );
  }
  roots.render(<Owner />, root);
  return {
    activation,
    container: containerRef.current!,
    unmount: () => {
      roots.render(null, root);
    },
  };
}

it("observes registrations made before and after the owner connects", () => {
  const early = document.createElement("div");
  const late = document.createElement("div");
  const { activation, container } = mountActivation((registry) => {
    registry.register(early, { top: null }, true, callbacks());
  });
  const { observers } = intersections;
  expect(observers.map(({ options }) => options)).toEqual([
    { root: container, rootMargin: "150% 0px" },
    { root: container, rootMargin: "50% 0px" },
  ]);
  for (const observer of observers)
    expect(observer.targets.has(early)).toBe(true);

  activation.register(late, { top: null }, true, callbacks());
  for (const observer of observers)
    expect(observer.targets.has(late)).toBe(true);
});

it("attaches the top-level box to a unit whose nested box registered first", () => {
  const { activation } = mountActivation();
  const unit: UnitHandle = { top: null };
  const top = document.createElement("div");
  const nested = top.appendChild(document.createElement("div"));
  const nestedCallbacks = callbacks();
  const topCallbacks = callbacks();

  activation.register(nested, unit, false, nestedCallbacks);
  expect(unit.top).toBeNull();
  const registration = activation.register(top, unit, true, topCallbacks);
  expect(unit.top).toBe(top);

  intersections.deliverByRootMargin("150% 0px", nested, true);
  expect(nested.hasAttribute("data-forced")).toBe(true);
  expect(nestedCallbacks.forced).toHaveBeenCalledExactlyOnceWith(true);
  expect(top.hasAttribute("data-forced")).toBe(false);
  expect(topCallbacks.forced).not.toHaveBeenCalled();

  registration.unregister();
  expect(unit.top).toBeNull();
  expect(intersections.has(nested)).toBe(true);
});

it("uses the near observer for forcing and the in-view observer for highlighting", () => {
  const { activation } = mountActivation();
  const box = document.createElement("div");
  const { forced, inView } = callbacks();
  activation.register(box, { top: null }, true, { forced, inView });

  intersections.deliverByRootMargin("150% 0px", box, true);
  expect(box.hasAttribute("data-forced")).toBe(true);
  expect(forced).toHaveBeenCalledExactlyOnceWith(true);
  expect(inView).not.toHaveBeenCalled();

  intersections.deliverByRootMargin("50% 0px", box, false);
  intersections.deliverByRootMargin("50% 0px", box, true);
  expect(inView.mock.calls).toEqual([[false], [true]]);
  expect(box.hasAttribute("data-forced")).toBe(true);
  expect(forced).toHaveBeenCalledTimes(1);

  intersections.deliverByRootMargin("150% 0px", box, false);
  expect(box.hasAttribute("data-forced")).toBe(false);
  expect(forced.mock.calls).toEqual([[true], [false]]);
  expect(inView).toHaveBeenCalledTimes(2);
});

it("unobserves both margins and ignores their queued deliveries after unregister", () => {
  const { activation } = mountActivation();
  const box = document.createElement("div");
  const listeners = callbacks();
  const registration = activation.register(box, { top: null }, true, listeners);
  const queued = intersections.observers.map(
    (observer) => observer.targets.get(box)!,
  );

  registration.unregister();
  for (const observer of intersections.observers)
    expect(observer.targets.has(box)).toBe(false);

  for (const deliver of queued) deliver(true);
  expect(listeners.forced).not.toHaveBeenCalled();
  expect(listeners.inView).not.toHaveBeenCalled();
  expect(box.hasAttribute("data-forced")).toBe(false);
});

it("disconnects both observers on owner unmount and allows late unregister", () => {
  const { activation, unmount } = mountActivation();
  const box = document.createElement("div");
  const registration = activation.register(
    box,
    { top: null },
    true,
    callbacks(),
  );
  const disconnects = intersections.observers.map((observer) =>
    vi.spyOn(observer, "disconnect"),
  );

  unmount();
  for (const disconnect of disconnects)
    expect(disconnect).toHaveBeenCalledOnce();
  expect(intersections.has(box)).toBe(false);
  registration.unregister();
});
