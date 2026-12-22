/** @vitest-environment jsdom */
import { act } from "preact/test-utils";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { actPoll, ownedRoots } from "../test-support/preactAct";

const roots = ownedRoots();
let resize: () => void;

beforeEach(() => {
  vi.stubGlobal("matchMedia", () => new EventTarget());
  vi.stubGlobal(
    "Path2D",
    class {
      rect() {}
      moveTo() {}
      lineTo() {}
      arc() {}
      closePath() {}
      addPath() {}
      bezierCurveTo() {}
    },
  );
  vi.spyOn(HTMLCanvasElement.prototype, "getContext").mockImplementation(
    (() =>
      new Proxy(
        { measureText: () => ({ width: 40 }) },
        {
          get: (target, key) =>
            key === "measureText" ? target.measureText : () => {},
          set: () => true,
        },
      )) as never,
  );
  vi.stubGlobal(
    "ResizeObserver",
    class {
      constructor(callback: () => void) {
        resize = callback;
      }
      observe() {}
      disconnect() {}
    },
  );
});

afterEach(() => {
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

const points: [number, number][] = [
  [0, 4],
  [20, 2],
  [35, 5],
  [50, 4],
  [65, 4],
  [80, 3],
  [100, 4],
];
const series = [{ label: "Recorded", slot: 1, points }];

async function mountChart(mark: "line" | "bar") {
  const { UsageChart } = await import("./UsageChart");
  let width = 1000;
  vi.spyOn(HTMLElement.prototype, "clientWidth", "get").mockImplementation(
    () => width,
  );
  const root = roots.create();
  roots.render(
    <UsageChart
      title="Usage"
      mark={mark}
      unit="MTok"
      from={0}
      to={100}
      bucketWidth={10}
      series={series}
    />,
    root,
  );
  await actPoll({
    description: "uPlot mount",
    ready: () => root.querySelector(".u-over") !== null,
  });
  await act(() => {
    resize();
  });
  const overlay = root.querySelector<HTMLElement>(".u-over")!;
  const cursor = root.querySelector<HTMLElement>(".u-cursor-x");
  const widthOfPlot = () => Number.parseFloat(overlay.style.width);
  return {
    root,
    overlay,
    cursor,
    widthOfPlot,
    move: (fraction: number) =>
      act(() => {
        overlay.dispatchEvent(
          new MouseEvent("mousemove", {
            clientX: fraction * widthOfPlot(),
            clientY: 150,
          }),
        );
      }),
    narrow: () => {
      width = 600;
      resize();
    },
    tooltip: () =>
      root.querySelector(".usage-chart-tooltip strong")?.textContent,
  };
}

const modes = [
  ["line", "line"],
  ["tokens", "bar"],
] as const;

for (const [name, mark] of modes) {
  for (const change of [
    "observer",
    "window resize",
    "ancestor scroll",
    "unrelated scroll",
  ] as const) {
    it(`${name} hover after ${change}`, async () => {
      const chart = await mountChart(mark);
      const tokenBar = name === "tokens";
      await chart.move(tokenBar ? 0.55 : 0.5);
      expect(chart.tooltip()).toBe("4 MTok");
      if (chart.cursor)
        expect(chart.cursor.classList.contains("u-off")).toBe(false);

      const unrelated = roots.create();
      await act(() => {
        if (change === "observer") chart.narrow();
        else if (change === "window resize")
          window.dispatchEvent(new Event("resize"));
        else if (change === "ancestor scroll")
          chart.root.dispatchEvent(new Event("scroll"));
        else unrelated.dispatchEvent(new Event("scroll"));
      });

      if (change === "unrelated scroll") {
        expect(chart.tooltip()).toBe("4 MTok");
      } else {
        expect(chart.tooltip()).toBeUndefined();
        if (chart.cursor)
          expect(chart.cursor.classList.contains("u-off")).toBe(true);
      }

      await chart.move(tokenBar ? 0.85 : 0.8);
      expect(chart.tooltip()).toBe("3 MTok");
    });
  }
}
