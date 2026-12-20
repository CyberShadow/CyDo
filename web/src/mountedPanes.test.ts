/** @vitest-environment jsdom */

import { h, render } from "preact";
import { act } from "preact/test-utils";
import { describe, expect, it, vi } from "vitest";
import {
  nextMountedPanes,
  PaneRetention,
  useMountedPanes,
} from "./mountedPanes";

describe("nextMountedPanes", () => {
  const eligible = () => true;

  it("adds a visit without evicting older panes", () => {
    expect(nextMountedPanes(["d", "c", "b", "a"], "e", eligible)).toEqual([
      "e",
      "d",
      "c",
      "b",
      "a",
    ]);
  });

  it("moves an existing pane to the front without duplicating it", () => {
    expect(nextMountedPanes(["c", "b", "a"], "a", eligible)).toEqual([
      "a",
      "c",
      "b",
    ]);
  });

  it("returns the same array when the visit leaves the order unchanged", () => {
    const previous = ["b", "a"];
    expect(nextMountedPanes(previous, "b", eligible)).toBe(previous);
  });

  it("prunes an ineligible pane even when revisiting the front", () => {
    expect(nextMountedPanes(["c", "b", "a"], "c", (id) => id !== "b")).toEqual([
      "c",
      "a",
    ]);
  });
});

describe("PaneRetention", () => {
  it("keeps a pane until its last editor releases its hold", () => {
    const retention = new PaneRetention();
    const releaseMessage = retention.hold("a");
    const releaseRaw = retention.hold("a");

    expect(retention.isScrolledUp("a")).toBe(false);
    expect(retention.retained("a")).toBe(true);
    expect(retention.retained("b")).toBe(false);
    releaseMessage();
    expect(retention.retained("a")).toBe(true);
    releaseRaw();
    expect(retention.retained("a")).toBe(false);
  });

  it("still retains a scrolled-up pane after an editor releases its hold", () => {
    const retention = new PaneRetention();
    retention.setScrolledUp("a", true);
    retention.hold("a")();

    expect(retention.retained("a")).toBe(true);
    retention.setScrolledUp("a", false);
    expect(retention.retained("a")).toBe(false);
  });

  it("forgets both reasons for retaining an unmounted pane", () => {
    const retention = new PaneRetention();
    retention.setScrolledUp("a", true);
    retention.hold("a");

    expect(retention.isScrolledUp("a")).toBe(true);
    retention.forget("a");
    expect(retention.isScrolledUp("a")).toBe(false);
    expect(retention.retained("a")).toBe(false);
  });
});

async function withPaneHost(
  target: number,
  run: (host: {
    visit: (active: string | null) => Promise<void>;
    advance: (ms: number) => Promise<void>;
    root: HTMLElement;
  }) => Promise<void>,
) {
  vi.useFakeTimers({ toFake: ["performance", "setTimeout", "clearTimeout"] });
  const root = document.createElement("div");
  const retention = new PaneRetention();
  function Host({ active }: { active: string | null }) {
    const { mountedSet } = useMountedPanes(
      active,
      null,
      () => true,
      {
        performance: {
          rendered_tasks: {
            target,
            unrender_after_ms: 300_000,
            idle_delay_ms: 2_000,
          },
        },
      },
      retention,
    );
    return h("div", null, [...mountedSet].join(""));
  }
  const advance = (ms: number) =>
    act(() => {
      vi.advanceTimersByTime(ms);
    });
  const visit = (active: string | null) =>
    act(() => {
      render(h(Host, { active }), root);
    });

  try {
    await run({ visit, advance, root });
  } finally {
    await act(() => {
      render(null, root);
    });
    vi.useRealTimers();
  }
}

it("evicts through a timer after the quiet window when idle callbacks are unavailable", async () => {
  expect(globalThis.requestIdleCallback).toBeUndefined();
  await withPaneHost(4, async ({ visit, advance, root }) => {
    for (const active of ["a", "b", "c", "d", "e"]) {
      await visit(active);
    }
    await advance(299_000);
    window.dispatchEvent(new Event("input"));
    await advance(1999);
    expect(root.textContent).toBe("edcba");
    await advance(2);
    expect(root.textContent).toBe("edcb");
  });
});

it("keeps the last-viewed pane with nothing active", async () => {
  await withPaneHost(1, async ({ visit, advance, root }) => {
    await visit("a");
    await advance(400_000);
    await visit("b");
    await visit(null);

    await advance(299_000);
    expect(root.textContent).toBe("ba");
    await advance(2_000);
    expect(root.textContent).toBe("b");
    await advance(600_000);
    expect(root.textContent).toBe("b");
  });
});

it("notifies only when the last retention reason ends", () => {
  const retention = new PaneRetention();
  const released = vi.fn();
  const unsubscribe = retention.onRelease(released);
  retention.setScrolledUp("a", true);
  const releaseMessage = retention.hold("a");
  const releaseRaw = retention.hold("a");
  releaseMessage();
  releaseRaw();
  expect(released).not.toHaveBeenCalled();

  retention.setScrolledUp("a", false);
  retention.setScrolledUp("a", false);
  expect(released.mock.calls).toEqual([["a"]]);

  const release = retention.hold("b");
  retention.forget("b");
  release();
  unsubscribe();
  retention.hold("c")();
  expect(released.mock.calls).toEqual([["a"]]);
});
